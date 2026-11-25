[CmdletBinding(DefaultParameterSetName = "Capture")]
param(
    # Nome curto do retrato, por exemplo 00-base ou 01-bifrost-instalado.
    [Parameter(Mandatory = $true, ParameterSetName = "Capture")]
    [ValidatePattern('^[A-Za-z0-9._-]+$')]
    [string]$Label,

    [Parameter(ParameterSetName = "Capture")]
    [Parameter(ParameterSetName = "Compare")]
    [string]$OutputDirectory = "C:\BifrostSnapshots",

    # Caminho do arquivo ou rótulo do retrato; um rótulo usa o retrato mais
    # recente com esse nome em OutputDirectory.
    [Parameter(Mandatory = $true, ParameterSetName = "Compare")]
    [string]$Before,

    [Parameter(Mandatory = $true, ParameterSetName = "Compare")]
    [string]$After,

    # Produtos que sofreram a operação entre os dois retratos, por exemplo
    # BifrostRemote,BifrostAgent no bootstrapper. Mudanças nos demais produtos
    # são tratadas como falha de coexistência.
    [Parameter(ParameterSetName = "Compare")]
    [ValidateSet("RustDesk", "BifrostRemote", "BifrostAgent", "Nenhum")]
    [string[]]$Operated = @("Nenhum"),

    # Use após reiniciar o Windows: processos e serviços com novo PID passam a
    # ser esperados e não contam como falha.
    [Parameter(ParameterSetName = "Compare")]
    [switch]$AllowRestart
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# O RustDesk deriva serviço, pastas, chave de desinstalação, protocolo, regra
# de firewall e impressora do nome do aplicativo. A extração do modo portátil
# usa o nome do executável em minúsculas.
$products = @(
    [PSCustomObject]@{
        Name = "RustDesk"; AppName = "RustDesk"; Executable = "rustdesk.exe"; ExtractDirectory = "rustdesk"
        UninstallKeys = @("RustDesk", "{54E86BC2-6C85-41F3-A9EB-1A94AC9B1F93}_is1"); Protocol = "rustdesk"
    },
    [PSCustomObject]@{
        Name = "BifrostRemote"; AppName = "BifrostRemote"; Executable = "BifrostRemote.exe"; ExtractDirectory = "bifrostremote"
        UninstallKeys = @("BifrostRemote"); Protocol = "bifrostremote"
    }
)
$productOrder = @("RustDesk", "BifrostRemote", "BifrostAgent", "Compartilhado")

function New-SnapshotEntry {
    param(
        [Parameter(Mandatory = $true)][string]$Product,
        [Parameter(Mandatory = $true)][string]$Category,
        [Parameter(Mandatory = $true)][string]$Key,
        [string]$Signature = "",
        # PIDs ficam fora da assinatura: mudam a cada reinício sem alterar o produto.
        [string]$Instance = ""
    )

    [PSCustomObject]@{ Product = $Product; Category = $Category; Key = $Key; Signature = $Signature; Instance = $Instance }
}

function Get-FileEntries {
    param([string]$Product, [string]$Root)

    if (-not (Test-Path -LiteralPath $Root)) {
        return
    }
    $item = Get-Item -LiteralPath $Root -Force
    $files = if ($item.PSIsContainer) {
        @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force -ErrorAction SilentlyContinue)
    } else {
        @($item)
    }
    foreach ($file in $files) {
        # Logs mudam a cada execução e não indicam sobrescrita.
        $relative = $file.FullName.Substring($Root.Length)
        if (@($relative -split '[\\/]' | Where-Object { $_ -in @("log", "logs") }).Count -gt 0) {
            continue
        }
        try {
            $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        } catch {
            $hash = "ilegivel"
        }
        New-SnapshotEntry -Product $Product -Category "Arquivo" -Key $file.FullName -Signature "$hash|$($file.Length)"
    }
}

function Get-IdentityEntries {
    param([string]$Product, [string]$AppName, [string]$ConfigRoot)

    # Somente ID e servidor; a senha nunca é lida, apenas o hash do arquivo.
    # O RustDesk guarda o ID cifrado em enc_id com uma chave da máquina e só
    # regrava o campo quando o ID muda, então um resumo do valor cifrado basta
    # para detectar troca de ID.
    $specs = @(
        @("$AppName.toml", "id", '(?m)^\s*enc_id\s*=\s*[''"]([^''"]+)[''"]', '(?m)^\s*id\s*=\s*[''"]([^''"]+)[''"]'),
        @("${AppName}2.toml", "servidor", '(?m)^\s*custom-rendezvous-server\s*=\s*[''"]([^''"]*)[''"]', $null)
    )
    foreach ($spec in $specs) {
        $path = Join-Path (Join-Path $ConfigRoot "config") $spec[0]
        if (-not (Test-Path -LiteralPath $path)) {
            continue
        }
        try {
            $content = [IO.File]::ReadAllText($path)
            $match = [regex]::Match($content, $spec[2])
            if ($match.Success -and $spec[1] -eq "id") {
                $digest = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($match.Groups[1].Value))
                $value = "cifrado " + (-join ($digest[0..5] | ForEach-Object { $_.ToString("x2") }))
            } elseif ($match.Success) {
                $value = $match.Groups[1].Value
            } elseif ($spec[3] -and ($plain = [regex]::Match($content, $spec[3])).Success) {
                $value = $plain.Groups[1].Value
            } elseif ($spec[1] -eq "id") {
                $value = "(ainda não gerado)"
            } else {
                $value = "(padrão do build)"
            }
        } catch {
            $value = "ilegivel"
        }
        New-SnapshotEntry -Product $Product -Category "Identidade" -Key "$path [$($spec[1])]" -Signature $value
    }
}

function Get-ServiceEntries {
    param([string]$Product, [string]$Name)

    $service = Get-CimInstance Win32_Service -Filter "Name='$Name'" -ErrorAction SilentlyContinue
    if ($service) {
        New-SnapshotEntry -Product $Product -Category "Serviço" -Key $Name `
            -Signature "$($service.State)|$($service.StartMode)|$($service.PathName)" -Instance "$($service.ProcessId)"
    }
}

function Get-ProcessEntries {
    param([string]$Product, [string]$Executable)

    $processes = @(Get-CimInstance Win32_Process -Filter "Name='$Executable'" -ErrorAction SilentlyContinue)
    foreach ($group in ($processes | Group-Object { "$($_.ExecutablePath) $($_.CommandLine)".Trim() })) {
        $ids = @($group.Group | ForEach-Object { [int]$_.ProcessId } | Sort-Object) -join ","
        New-SnapshotEntry -Product $Product -Category "Processo" -Key $group.Name -Signature "$($group.Count)" -Instance $ids
    }
}

function Get-RegistryEntries {
    param([string]$Product, [string[]]$UninstallKeys, [string]$Protocol)

    $bases = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"
    )
    foreach ($base in $bases) {
        foreach ($name in $UninstallKeys) {
            $path = Join-Path $base $name
            if (-not (Test-Path -LiteralPath $path)) {
                continue
            }
            $key = Get-Item -LiteralPath $path
            $values = foreach ($value in @("DisplayName", "DisplayVersion", "InstallLocation", "UninstallString")) { "$($key.GetValue($value))" }
            New-SnapshotEntry -Product $Product -Category "Registro" -Key $path -Signature ($values -join "|")
        }
    }
    $command = "HKLM:\SOFTWARE\Classes\$Protocol\shell\open\command"
    if (Test-Path -LiteralPath $command) {
        New-SnapshotEntry -Product $Product -Category "Registro" -Key $command -Signature "$((Get-Item -LiteralPath $command).GetValue(''))"
    }
}

function Get-FirewallEntries {
    param([string]$Product, [string]$AppName)

    $rules = @(Get-NetFirewallRule -DisplayName "$AppName Service" -ErrorAction SilentlyContinue)
    foreach ($group in ($rules | Group-Object { "$($_.DisplayName) [$($_.Direction)]" })) {
        $signatures = foreach ($rule in $group.Group) {
            $program = ($rule | Get-NetFirewallApplicationFilter).Program
            "$($rule.Enabled)|$($rule.Action)|$program"
        }
        New-SnapshotEntry -Product $Product -Category "Firewall" -Key $group.Name -Signature (($signatures | Sort-Object) -join ";")
    }
}

function Get-PrinterEntries {
    param([string]$Product, [string]$AppName)

    try {
        foreach ($printer in @(Get-Printer -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "*$AppName*" })) {
            New-SnapshotEntry -Product $Product -Category "Impressora" -Key $printer.Name -Signature "$($printer.DriverName)|$($printer.PortName)"
        }
    } catch {
        Write-Warning "Não foi possível listar impressoras: $($_.Exception.Message)"
    }
}

function Get-SharedEntries {
    # Os drivers de monitor virtual e os certificados de teste não usam o nome
    # do aplicativo; a desinstalação de qualquer produto pode removê-los.
    try {
        $devices = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
            "$($_.FriendlyName) $($_.InstanceId)" -match 'RustDesk|usbmmidd|Mobile Monitor|Amyuni'
        })
        foreach ($device in $devices) {
            New-SnapshotEntry -Product "Compartilhado" -Category "Driver" -Key $device.InstanceId -Signature "$($device.Status)|$($device.FriendlyName)"
        }
    } catch {
        Write-Warning "Não foi possível listar drivers: $($_.Exception.Message)"
    }
    foreach ($store in @("Cert:\LocalMachine\Root", "Cert:\LocalMachine\TrustedPublisher")) {
        foreach ($certificate in @(Get-ChildItem -LiteralPath $store -ErrorAction SilentlyContinue | Where-Object { $_.Subject -match 'RustDesk|Amyuni' })) {
            New-SnapshotEntry -Product "Compartilhado" -Category "Certificado" -Key "$store\$($certificate.Thumbprint)" -Signature $certificate.Subject
        }
    }
}

function Get-ProductEntries {
    param([Parameter(Mandatory = $true)]$Product)

    $app = $Product.AppName
    $configRoots = @(
        (Join-Path $env:WINDIR "ServiceProfiles\LocalService\AppData\Roaming\$app"),
        (Join-Path $env:WINDIR "System32\config\systemprofile\AppData\Roaming\$app"),
        (Join-Path $env:APPDATA $app)
    )
    $roots = @(
        (Join-Path $env:ProgramFiles $app),
        (Join-Path ${env:ProgramFiles(x86)} $app),
        (Join-Path $env:LOCALAPPDATA $Product.ExtractDirectory),
        (Join-Path $env:ProgramData "Microsoft\Windows\Start Menu\Programs\$app"),
        (Join-Path $env:ProgramData "Microsoft\Windows\Start Menu\Programs\Startup\$app Tray.lnk"),
        (Join-Path $env:PUBLIC "Desktop\$app.lnk")
    ) + $configRoots

    foreach ($root in $roots) {
        Get-FileEntries -Product $Product.Name -Root $root
    }
    foreach ($root in $configRoots) {
        Get-IdentityEntries -Product $Product.Name -AppName $app -ConfigRoot $root
    }
    Get-ServiceEntries -Product $Product.Name -Name $app
    Get-ProcessEntries -Product $Product.Name -Executable $Product.Executable
    Get-RegistryEntries -Product $Product.Name -UninstallKeys $Product.UninstallKeys -Protocol $Product.Protocol
    Get-FirewallEntries -Product $Product.Name -AppName $app
    Get-PrinterEntries -Product $Product.Name -AppName $app
}

function Get-AgentEntries {
    foreach ($root in @((Join-Path $env:ProgramFiles "Bifrost"), (Join-Path $env:ProgramData "Bifrost"))) {
        Get-FileEntries -Product "BifrostAgent" -Root $root
    }
    Get-ServiceEntries -Product "BifrostAgent" -Name "BifrostAgent"
    Get-ProcessEntries -Product "BifrostAgent" -Executable "BifrostAgent.exe"
}

function Write-CaptureSummary {
    param([Parameter(Mandatory = $true)][object[]]$Entries)

    foreach ($product in $productOrder) {
        $own = @($Entries | Where-Object { $_.Product -eq $product })
        Write-Host ""
        Write-Host "== $product"
        if ($own.Count -eq 0) {
            Write-Host "   nada encontrado"
            continue
        }
        if ($product -ne "Compartilhado") {
            $service = @($own | Where-Object { $_.Category -eq "Serviço" })
            $state = if ($service.Count -gt 0) { $service[0].Signature.Split('|')[0] } else { "não instalado" }
            $processes = 0
            foreach ($group in @($own | Where-Object { $_.Category -eq "Processo" })) { $processes += [int]$group.Signature }
            Write-Host "   serviço:    $state"
            Write-Host "   processos:  $processes"
        }
        foreach ($identity in @($own | Where-Object { $_.Category -eq "Identidade" })) {
            Write-Host "   $($identity.Key): $($identity.Signature)"
        }
        foreach ($category in @("Arquivo", "Registro", "Firewall", "Impressora", "Driver", "Certificado")) {
            $count = @($own | Where-Object { $_.Category -eq $category }).Count
            if ($count -gt 0) {
                Write-Host ("   {0,-11} {1}" -f "${category}:", $count)
            }
        }
    }
}

function Compare-SnapshotEntries {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$BeforeEntries,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$AfterEntries
    )

    # Hashtables do PowerShell ignoram maiúsculas, como os caminhos do Windows.
    $beforeIndex = @{}
    foreach ($entry in $BeforeEntries) { $beforeIndex["$($entry.Product)|$($entry.Category)|$($entry.Key)"] = $entry }
    $afterIndex = @{}
    foreach ($entry in $AfterEntries) { $afterIndex["$($entry.Product)|$($entry.Category)|$($entry.Key)"] = $entry }

    foreach ($id in $beforeIndex.Keys) {
        $old = $beforeIndex[$id]
        if (-not $afterIndex.ContainsKey($id)) {
            [PSCustomObject]@{ Product = $old.Product; Category = $old.Category; Kind = "removido"; Key = $old.Key; Before = $old.Signature; After = "" }
            continue
        }
        $new = $afterIndex[$id]
        if ($old.Signature -cne $new.Signature) {
            [PSCustomObject]@{ Product = $old.Product; Category = $old.Category; Kind = "alterado"; Key = $old.Key; Before = $old.Signature; After = $new.Signature }
        } elseif ($old.Instance -cne $new.Instance) {
            [PSCustomObject]@{ Product = $old.Product; Category = $old.Category; Kind = "reiniciado"; Key = $old.Key; Before = $old.Instance; After = $new.Instance }
        }
    }
    foreach ($id in $afterIndex.Keys) {
        if (-not $beforeIndex.ContainsKey($id)) {
            $new = $afterIndex[$id]
            [PSCustomObject]@{ Product = $new.Product; Category = $new.Category; Kind = "adicionado"; Key = $new.Key; Before = ""; After = $new.Signature }
        }
    }
}

function Write-ComparisonReport {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Changes,
        [Parameter(Mandatory = $true)][string[]]$Operated,
        [switch]$AllowRestart
    )

    $symbols = @{ adicionado = "+"; removido = "-"; alterado = "~"; reiniciado = "R" }
    $failures = @()
    foreach ($product in $productOrder) {
        $own = @($Changes | Where-Object { $_.Product -eq $product } | Sort-Object Category, Kind, Key)
        $real = @($own | Where-Object { $_.Kind -ne "reiniciado" })

        if ($own.Count -eq 0) {
            $verdict = "sem alterações"
        } elseif ($product -in $Operated) {
            $verdict = "alterado pela operação ($($own.Count) mudança(s), esperado)"
        } elseif ($product -eq "Compartilhado") {
            $verdict = "ATENÇÃO: recursos compartilhados mudaram ($($own.Count))"
        } elseif ($real.Count -gt 0) {
            $verdict = "FALHA: $($real.Count) mudança(s) em um produto que não foi operado"
            $failures += $product
        } elseif ($AllowRestart) {
            $verdict = "reiniciado (esperado após reinicialização)"
        } else {
            $verdict = "FALHA: processos ou serviço reiniciados sem terem sido operados"
            $failures += $product
        }

        Write-Host ""
        Write-Host "== ${product}: $verdict"
        # Serviço, processos, identidade e registro explicam uma falha melhor que arquivos.
        $listed = @($own | Where-Object { $_.Category -ne "Arquivo" }) + @($own | Where-Object { $_.Category -eq "Arquivo" })
        if ($product -in $Operated) {
            # No produto operado, centenas de arquivos novos escondem o que
            # importa; os arquivos viram uma contagem e os demais itens aparecem.
            $files = @($own | Where-Object { $_.Category -eq "Arquivo" })
            foreach ($kind in @("adicionado", "removido", "alterado")) {
                $count = @($files | Where-Object { $_.Kind -eq $kind }).Count
                if ($count -gt 0) {
                    Write-Host "   $($symbols[$kind]) [Arquivo] $count $kind(s)"
                }
            }
            $listed = @($own | Where-Object { $_.Category -ne "Arquivo" })
        }
        $shown = 0
        foreach ($change in $listed) {
            if ($shown -ge 25) {
                Write-Host "   ... e mais $($listed.Count - $shown) mudança(s)"
                break
            }
            $line = "   $($symbols[$change.Kind]) [$($change.Category)] $($change.Key)"
            # Para arquivos, a assinatura é só hash e tamanho; o caminho basta.
            if ($change.Kind -in @("alterado", "reiniciado") -and $change.Category -ne "Arquivo") {
                $line += ": $($change.Before) -> $($change.After)"
            }
            Write-Host $line
            $shown++
        }
    }

    Write-Host ""
    if ($failures.Count -gt 0) {
        Write-Host "Resultado: FALHA de coexistência em $($failures -join ', ')."
        return $false
    }
    $operatedProducts = @($Operated | Where-Object { $_ -ne "Nenhum" })
    $scope = if ($operatedProducts.Count -eq 0) { "nenhum produto" } else { "nenhum produto além de $($operatedProducts -join ', ')" }
    Write-Host "Resultado: OK, $scope foi alterado."
    return $true
}

function Read-Snapshot {
    param(
        [Parameter(Mandatory = $true)][string]$Reference,
        [Parameter(Mandatory = $true)][string]$Directory
    )

    $path = $Reference
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $latest = @(Get-ChildItem -LiteralPath $Directory -Filter "*-$Reference.json" -File -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending | Select-Object -First 1)
        if ($latest.Count -eq 0) {
            throw "Retrato '$Reference' não encontrado em $Directory."
        }
        $path = $latest[0].FullName
    }
    return Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
}

if ($PSCmdlet.ParameterSetName -eq "Compare") {
    $beforeSnapshot = Read-Snapshot -Reference $Before -Directory $OutputDirectory
    $afterSnapshot = Read-Snapshot -Reference $After -Directory $OutputDirectory
    Write-Host "Comparando '$($beforeSnapshot.label)' ($($beforeSnapshot.capturedAt)) com '$($afterSnapshot.label)' ($($afterSnapshot.capturedAt))"
    Write-Host "Produto operado: $($Operated -join ', ')"
    $changes = @(Compare-SnapshotEntries -BeforeEntries @($beforeSnapshot.entries) -AfterEntries @($afterSnapshot.entries))
    $ok = Write-ComparisonReport -Changes $changes -Operated $Operated -AllowRestart:$AllowRestart
    if (-not $ok) {
        exit 1
    }
    exit 0
}

$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Execute como Administrador: o perfil LocalService, o firewall e os drivers exigem elevação."
}

$entries = @(
    foreach ($product in $products) { Get-ProductEntries -Product $product }
    Get-AgentEntries
    Get-SharedEntries
)
$snapshot = [ordered]@{
    label = $Label
    capturedAt = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    computer = $env:COMPUTERNAME
    user = $env:USERNAME
    entries = $entries
}
New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
$path = Join-Path $OutputDirectory ("{0:yyyyMMdd-HHmmss}-{1}.json" -f (Get-Date), $Label)
[IO.File]::WriteAllText($path, ($snapshot | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))

Write-Host "Retrato '$Label' salvo em $path"
Write-CaptureSummary -Entries $entries
