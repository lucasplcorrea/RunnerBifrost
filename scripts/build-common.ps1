# Funções compartilhadas pelos builds do BifrostRemote (Flutter x64 e sciter
# x86). Carregado com dot-sourcing; não executa nada sozinho.

function Write-Step {
    param([Parameter(Mandatory = $true)][string]$Message)

    Write-Host ""
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] $Message"
}

function Get-LockValues {
    param([Parameter(Mandatory = $true)][string]$Path)

    $values = @{}
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match '^([A-Z0-9_]+)=(.+)$') {
            $values[$Matches[1]] = $Matches[2]
        }
    }
    return $values
}

function Require-Command {
    param([Parameter(Mandatory = $true)][string]$Name)

    $command = Get-Command $Name -ErrorAction SilentlyContinue
    if (-not $command) {
        throw "Comando obrigatório não encontrado: $Name"
    }
    return $command.Source
}

function Invoke-Native {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter()][string[]]$Arguments = @()
    )

    Write-Host "> $FilePath $($Arguments -join ' ')"
    # Windows PowerShell 5.1 converte cada linha de stderr de um programa
    # nativo em NativeCommandError e, com ErrorActionPreference=Stop, encerra o
    # script mesmo quando o programa termina com sucesso. rustup, cargo, git,
    # flutter e vcpkg escrevem progresso em stderr; o resultado é decidido
    # somente pelo exit code.
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        # Uma linha vazia em stderr vira um ErrorRecord sem mensagem, cuja
        # conversão para texto mostraria "System.Management.Automation.RemoteException".
        & $FilePath @Arguments 2>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { "$_" }
        } | Out-Host
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
    if ($exitCode -ne 0) {
        throw "O comando falhou com código ${exitCode}: $FilePath"
    }
}

function Get-NativeOutput {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter()][string[]]$Arguments = @()
    )

    # Como Invoke-Native, mas devolve somente o stdout para ser interpretado.
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $output = @(& $FilePath @Arguments 2>$null)
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
    if ($exitCode -ne 0) {
        throw "O comando falhou com código ${exitCode}: $FilePath"
    }
    return $output
}

function Test-NativeSuccess {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter()][string[]]$Arguments = @()
    )

    # Windows PowerShell converte a saída stderr de programas nativos em
    # NativeCommandError quando ErrorActionPreference=Stop. Alguns probes, como
    # `git apply --check`, usam código de saída diferente de zero como resultado
    # esperado; nesses casos precisamos avaliar somente o exit code.
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        & $FilePath @Arguments 2>$null | Out-Null
        return $LASTEXITCODE -eq 0
    } finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
}

function Get-CheckedDownload {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Sha256,
        [Parameter(Mandatory = $true)][string]$Destination
    )

    if (Test-Path -LiteralPath $Destination) {
        $currentHash = (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($currentHash -eq $Sha256.ToLowerInvariant()) {
            return
        }
        Remove-Item -LiteralPath $Destination -Force
    }

    Write-Host "Baixando $Url"
    Invoke-WebRequest -Uri $Url -OutFile $Destination
    $downloadedHash = (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($downloadedHash -ne $Sha256.ToLowerInvariant()) {
        Remove-Item -LiteralPath $Destination -Force
        throw "SHA-256 inesperado para $Url"
    }
}

function Assert-ServerParameters {
    param(
        [Parameter(Mandatory = $true)][string]$Server,
        [Parameter(Mandatory = $true)][string]$Key
    )

    if ($Server -notmatch '^[A-Za-z0-9.-]+(:\d{1,5})?$') {
        throw "RendezvousServer inválido: use somente host ou host:porta, por exemplo rustdesk.bc2c.com.br."
    }
    try {
        $keyBytes = [Convert]::FromBase64String($Key)
    } catch {
        throw "ServerKey inválida: informe a chave pública do hbbs em Base64 (conteúdo de id_ed25519.pub)."
    }
    if ($keyBytes.Length -ne 32) {
        throw "ServerKey inválida: a chave pública do hbbs deve conter 32 bytes em Base64."
    }
}

function Set-EmbeddedServer {
    param(
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [string]$Server,
        [string]$Key,
        [switch]$ValidateOnly
    )

    # O RustDesk 1.5.0 não lê o servidor padrão de variáveis de build; as duas
    # constantes abaixo são a única origem do servidor e da chave padrão.
    $definitions = @(
        [PSCustomObject]@{
            Name = "RENDEZVOUS_SERVERS"
            Pattern = '(?m)^pub const RENDEZVOUS_SERVERS: &\[&str\] = &\[[^\r\n]*\];'
            Line = "pub const RENDEZVOUS_SERVERS: &[&str] = &[`"$Server`"];"
        },
        [PSCustomObject]@{
            Name = "RS_PUB_KEY"
            Pattern = '(?m)^pub const RS_PUB_KEY: &str = "[^"\r\n]*";'
            Line = "pub const RS_PUB_KEY: &str = `"$Key`";"
        }
    )
    $original = [IO.File]::ReadAllText($ConfigPath)
    $updated = $original
    foreach ($definition in $definitions) {
        $found = [regex]::Matches($updated, $definition.Pattern)
        if ($found.Count -ne 1) {
            throw "Constante $($definition.Name) não encontrada exatamente uma vez em $ConfigPath."
        }
        if (-not $ValidateOnly) {
            $match = $found[0]
            $updated = $updated.Substring(0, $match.Index) + $definition.Line + $updated.Substring($match.Index + $match.Length)
        }
    }
    if ($ValidateOnly) {
        return
    }
    # Gravar somente quando houver diferença preserva o cache incremental do
    # Cargo entre builds com o mesmo servidor.
    if ($updated -cne $original) {
        [IO.File]::WriteAllText($ConfigPath, $updated, [Text.UTF8Encoding]::new($false))
        Write-Host "Servidor $Server embutido em $ConfigPath"
    } else {
        Write-Host "Servidor $Server já estava embutido em $ConfigPath"
    }
}

function Test-BinaryContains {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Text,
        [switch]$IgnoreCase
    )

    # Latin-1 mapeia cada byte para um caractere, permitindo procurar strings
    # ASCII dentro de um binário sem depender da codificação do arquivo.
    $content = [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($Path))
    $comparison = if ($IgnoreCase) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    return $content.IndexOf($Text, $comparison) -ge 0
}

function Assert-PreparedSource {
    param(
        [Parameter(Mandatory = $true)][string]$Git,
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$ClientDirectory,
        [Parameter(Mandatory = $true)][string]$ExpectedCommit
    )

    # Confere a fonte gerada por prepare-source.sh e devolve o commit dela.
    $sourceCommit = (& $Git -C $Source rev-parse HEAD).Trim()
    if ($sourceCommit -ne $ExpectedCommit) {
        throw "Fonte RustDesk em commit inesperado: $sourceCommit"
    }
    $identityFile = Join-Path $Source "src\bifrost_product.rs"
    if (-not (Test-Path -LiteralPath $identityFile)) {
        throw "Patch BifrostRemote não encontrado na fonte preparada."
    }
    $identity = Get-Content -LiteralPath $identityFile -Raw
    if ($identity -notmatch 'APP_NAME: &str = "BifrostRemote"') {
        throw "A identidade aplicada não é BifrostRemote."
    }
    # A marca da BC2C é copiada por prepare-source.sh; sem ela o cliente sairia
    # com o ícone e o logotipo do RustDesk.
    $brandingRoot = Join-Path $ClientDirectory "branding\files"
    foreach ($asset in Get-ChildItem -LiteralPath $brandingRoot -Recurse -File) {
        $relative = $asset.FullName.Substring($brandingRoot.Length).TrimStart("\", "/")
        $target = Join-Path $Source $relative
        if (-not (Test-Path -LiteralPath $target) -or (Get-FileHash -LiteralPath $target).Hash -ne (Get-FileHash -LiteralPath $asset.FullName).Hash) {
            throw "Arquivo de marca ausente ou diferente na fonte: $relative. Prepare a fonte novamente."
        }
    }
    return $sourceCommit
}

function Get-BuildProvenance {
    param(
        [Parameter(Mandatory = $true)][string]$Git,
        [Parameter(Mandatory = $true)][string]$ClientDirectory
    )

    # Commit do Bifrost e hash de cada patch, gravados no manifesto do build.
    $commit = "unknown"
    $dirty = $null
    try {
        $revision = "$(& $Git -C $ClientDirectory rev-parse HEAD)".Trim()
        if ($LASTEXITCODE -eq 0 -and $revision) {
            $commit = $revision
            $dirty = [bool](& $Git -C $ClientDirectory status --porcelain)
        }
    } catch {
        Write-Host "Não foi possível identificar o commit do Bifrost: $($_.Exception.Message)"
    }
    $patches = @(Get-ChildItem -LiteralPath (Join-Path $ClientDirectory "patches") -Filter "*.patch" | Sort-Object Name | ForEach-Object {
        [PSCustomObject]@{ name = $_.Name; sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant() }
    })
    return [PSCustomObject]@{
        Bifrost = [ordered]@{ commit = $commit; dirty = $dirty }
        Patches = $patches
    }
}

function Write-ArtifactChecksum {
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    # Grava <arquivo>.sha256 no formato do sha256sum e devolve o hash.
    $hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    Set-Content -LiteralPath "$Path.sha256" -Value "$hash  $(Split-Path -Leaf $Path)" -Encoding Ascii
    return $hash
}
