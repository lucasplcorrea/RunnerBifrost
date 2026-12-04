[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$SourceDirectory,

    [string]$OutputDirectory = (Join-Path $PSScriptRoot "..\artifacts"),

    [string]$CacheDirectory,

    # Servidor ID/relay da BC2C e chave pública do hbbs. Ficam embutidos no
    # binário para que o atendimento rápido funcione sem configuração manual.
    [string]$RendezvousServer,

    [string]$ServerKey,

    [switch]$PreflightOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

function Write-Step {
    param([Parameter(Mandatory = $true)][string]$Message)

    Write-Host ""
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] $Message"
}

function Test-SymbolicLinkSupport {
    param([Parameter(Mandatory = $true)][string]$Root)

    $probeDirectory = Join-Path $Root "symlink-probe-$([Guid]::NewGuid().ToString('N'))"
    $target = Join-Path $probeDirectory "target.txt"
    $link = Join-Path $probeDirectory "link.txt"
    $supported = $false
    try {
        New-Item -ItemType Directory -Path $probeDirectory | Out-Null
        Set-Content -LiteralPath $target -Value "bifrost" -Encoding Ascii
        # No Windows PowerShell 5.1, New-Item -ItemType SymbolicLink exige
        # Administrador mesmo com o Modo de Desenvolvedor ativo. O mklink usa
        # SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE, como o Flutter, e por
        # isso reflete o que o build realmente consegue fazer.
        $created = Test-NativeSuccess -FilePath "cmd.exe" -Arguments @("/c", "mklink", $link, $target)
        $supported = $created -and (Test-Path -LiteralPath $link)
    } catch {
        $supported = $false
    } finally {
        if (Test-Path -LiteralPath $probeDirectory) {
            Remove-Item -LiteralPath $probeDirectory -Recurse -Force
        }
    }
    return $supported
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

function Get-FlutterSdk {
    param(
        [Parameter(Mandatory = $true)][string]$Version,
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Sha256,
        [Parameter(Mandatory = $true)][string]$CacheRoot
    )

    $archive = Join-Path $CacheRoot "flutter-$Version.zip"
    $versionDirectory = Join-Path $CacheRoot "flutter-$Version"
    $sdkDirectory = Join-Path $versionDirectory "flutter"
    $flutter = Join-Path $sdkDirectory "bin\flutter.bat"

    Get-CheckedDownload -Url $Url -Sha256 $Sha256 -Destination $archive
    if (-not (Test-Path -LiteralPath $flutter)) {
        if (Test-Path -LiteralPath $versionDirectory) {
            Remove-Item -LiteralPath $versionDirectory -Recurse -Force
        }
        New-Item -ItemType Directory -Path $versionDirectory | Out-Null
        Expand-Archive -LiteralPath $archive -DestinationPath $versionDirectory
    }

    # A primeira execução do Flutter escreve o banner de boas-vindas e o aviso
    # de telemetria no stdout. Isso contamina a saída de --version --machine e
    # fazia o PowerShell tentar interpretar o banner inteiro como JSON.
    try {
        Invoke-Native -FilePath $flutter -Arguments @("--disable-analytics")
    } catch {
        throw "Não foi possível desabilitar a telemetria do Flutter em ${sdkDirectory}: $($_.Exception.Message)"
    }

    try {
        $versionOutput = @(Get-NativeOutput -FilePath $flutter -Arguments @("--version", "--machine"))
    } catch {
        throw "Não foi possível consultar a versão do Flutter em ${sdkDirectory}: $($_.Exception.Message)"
    }
    # O aviso de telemetria da primeira execução pode aparecer antes ou depois
    # do JSON, então somente o objeto entre a primeira e a última chave é lido.
    $versionText = $versionOutput -join [Environment]::NewLine
    $jsonStart = $versionText.IndexOf("{")
    $jsonEnd = $versionText.LastIndexOf("}")
    if ($jsonStart -lt 0 -or $jsonEnd -lt $jsonStart) {
        throw "O Flutter não retornou os metadados de versão esperados em $sdkDirectory"
    }
    try {
        $metadata = $versionText.Substring($jsonStart, $jsonEnd - $jsonStart + 1) | ConvertFrom-Json
    } catch {
        throw "O Flutter retornou metadados de versão inválidos em ${sdkDirectory}: $($_.Exception.Message)"
    }
    if ($metadata.frameworkVersion -ne $Version) {
        throw "Flutter em $sdkDirectory é $($metadata.frameworkVersion), esperado $Version"
    }
    return $sdkDirectory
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

function Get-MsiColumnValues {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Query
    )

    # O objeto COM do Windows Installer não expõe tipos ao PowerShell 5.1;
    # os métodos precisam ser chamados por InvokeMember.
    $installer = New-Object -ComObject WindowsInstaller.Installer
    $database = $installer.GetType().InvokeMember("OpenDatabase", "InvokeMethod", $null, $installer, @($Path, 0))
    $view = $database.GetType().InvokeMember("OpenView", "InvokeMethod", $null, $database, @($Query))
    [void]$view.GetType().InvokeMember("Execute", "InvokeMethod", $null, $view, $null)
    $values = @()
    while ($true) {
        $record = $view.GetType().InvokeMember("Fetch", "InvokeMethod", $null, $view, $null)
        if ($null -eq $record) { break }
        $values += $record.GetType().InvokeMember("StringData", "GetProperty", $null, $record, 1)
    }
    [void]$view.GetType().InvokeMember("Close", "InvokeMethod", $null, $view, $null)
    [void][Runtime.InteropServices.Marshal]::ReleaseComObject($view)
    [void][Runtime.InteropServices.Marshal]::ReleaseComObject($database)
    return $values
}

function Install-CargoTool {
    param(
        [Parameter(Mandatory = $true)][string]$Cargo,
        [Parameter(Mandatory = $true)][string]$Package,
        [Parameter(Mandatory = $true)][string]$Version,
        [Parameter()][string[]]$ExtraArguments = @()
    )

    $arguments = @("install", $Package, "--version", $Version, "--locked") + $ExtraArguments
    Invoke-Native -FilePath $Cargo -Arguments $arguments
}

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw "Este build precisa ser executado em Windows x64."
}
if (-not [Environment]::Is64BitOperatingSystem) {
    throw "Windows x64 é obrigatório."
}
if ([string]::IsNullOrWhiteSpace($CacheDirectory)) {
    $CacheDirectory = Join-Path $env:LOCALAPPDATA "BifrostRemoteBuild"
}

$clientDirectory = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$source = (Resolve-Path $SourceDirectory).Path
$buildLock = Get-LockValues -Path (Join-Path $clientDirectory "build.lock")
$upstreamLock = Get-LockValues -Path (Join-Path $clientDirectory "upstream.lock")

New-Item -ItemType Directory -Path $CacheDirectory -Force | Out-Null
New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null

$git = Require-Command "git.exe"
$rustup = Require-Command "rustup.exe"
$python = Require-Command "python.exe"

$sourceCommit = (& $git -C $source rev-parse HEAD).Trim()
if ($sourceCommit -ne $upstreamLock.RUSTDESK_COMMIT) {
    throw "Fonte RustDesk em commit inesperado: $sourceCommit"
}
$identityFile = Join-Path $source "src\bifrost_product.rs"
if (-not (Test-Path -LiteralPath $identityFile)) {
    throw "Patch BifrostRemote não encontrado na fonte preparada."
}
$identity = Get-Content -LiteralPath $identityFile -Raw
if ($identity -notmatch 'APP_NAME: &str = "BifrostRemote"') {
    throw "A identidade aplicada não é BifrostRemote."
}
# O serviço instalado aponta para <APP_NAME>.exe. Se o Flutter continuar
# gerando rustdesk.exe, o serviço quebra e o pacote passa a disputar processos
# e diretórios com o RustDesk oficial.
$flutterCMake = Get-Content -LiteralPath (Join-Path $source "flutter\windows\CMakeLists.txt") -Raw
if ($flutterCMake -notmatch 'set\(BINARY_NAME "BifrostRemote"\)') {
    throw "O executável Flutter não se chama BifrostRemote.exe. Prepare a fonte novamente com todos os patches."
}
$buildScript = Get-Content -LiteralPath (Join-Path $source "build.py") -Raw
if ($buildScript -notmatch [regex]::Escape('{flutter_build_dir_2}/BifrostRemote.exe')) {
    throw "O empacotador portátil não usa BifrostRemote.exe. Prepare a fonte novamente com todos os patches."
}
# A marca da BC2C é copiada por prepare-source.sh; sem ela o cliente sairia com o
# ícone e o logotipo do RustDesk.
$brandingRoot = Join-Path $clientDirectory "branding\files"
foreach ($asset in Get-ChildItem -LiteralPath $brandingRoot -Recurse -File) {
    $relative = $asset.FullName.Substring($brandingRoot.Length).TrimStart("\", "/")
    $target = Join-Path $source $relative
    if (-not (Test-Path -LiteralPath $target) -or (Get-FileHash -LiteralPath $target).Hash -ne (Get-FileHash -LiteralPath $asset.FullName).Hash) {
        throw "Arquivo de marca ausente ou diferente na fonte: $relative. Prepare a fonte novamente."
    }
}
$hbbConfig = Join-Path $source "libs\hbb_common\src\config.rs"
Set-EmbeddedServer -ConfigPath $hbbConfig -ValidateOnly
$serverConfigured = -not ([string]::IsNullOrWhiteSpace($RendezvousServer) -and [string]::IsNullOrWhiteSpace($ServerKey))
if ($serverConfigured -or -not $PreflightOnly) {
    if ([string]::IsNullOrWhiteSpace($RendezvousServer) -or [string]::IsNullOrWhiteSpace($ServerKey)) {
        throw "Informe -RendezvousServer e -ServerKey. Sem eles o cliente usaria o servidor público do RustDesk."
    }
    $RendezvousServer = $RendezvousServer.Trim()
    $ServerKey = $ServerKey.Trim()
    Assert-ServerParameters -Server $RendezvousServer -Key $ServerKey
}

if (-not $env:LIBCLANG_PATH) {
    $defaultLlvm = "C:\Program Files\LLVM\bin"
    if (Test-Path -LiteralPath (Join-Path $defaultLlvm "clang.exe")) {
        $env:LIBCLANG_PATH = $defaultLlvm
    } else {
        throw "Defina LIBCLANG_PATH para o diretório bin do LLVM $($buildLock.LLVM_VERSION)."
    }
}
$clang = Join-Path $env:LIBCLANG_PATH "clang.exe"
if (-not (Test-Path -LiteralPath $clang)) {
    throw "clang.exe não encontrado em LIBCLANG_PATH=$env:LIBCLANG_PATH"
}
$clangVersion = (& $clang --version | Select-Object -First 1)
if ($clangVersion -notmatch [regex]::Escape($buildLock.LLVM_VERSION)) {
    throw "LLVM incompatível: $clangVersion; esperado $($buildLock.LLVM_VERSION)."
}

$vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
if (-not (Test-Path -LiteralPath $vswhere)) {
    throw "Visual Studio Installer não encontrado. Instale o Visual Studio 2022 com Desktop development with C++."
}
$visualStudioResult = @(& $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath)
$visualStudioPath = $visualStudioResult | Select-Object -First 1
if ([string]::IsNullOrWhiteSpace($visualStudioPath)) {
    throw "Visual Studio 2022 com o workload Desktop development with C++ não foi encontrado."
}
$visualStudioPath = $visualStudioPath.Trim()
$requiredVisualStudioComponents = @(
    [PSCustomObject]@{
        Id = "Microsoft.VisualStudio.ComponentGroup.VC.Tools.142.x86.x64"
        Name = "MSVC v142 - VS 2019 C++ x64/x86 build tools"
    },
    [PSCustomObject]@{
        Id = "Microsoft.VisualStudio.Component.VC.CMake.Project"
        Name = "C++ CMake tools for Windows"
    }
)
$missingVisualStudioComponents = @()
foreach ($component in $requiredVisualStudioComponents) {
    $componentResult = @(
        & $vswhere -latest -products * -requires $component.Id -property installationPath
    ) | Select-Object -First 1
    $componentPath = if ($null -ne $componentResult) { $componentResult.Trim() } else { "" }
    if (-not [string]::Equals($componentPath, $visualStudioPath, [StringComparison]::OrdinalIgnoreCase)) {
        $missingVisualStudioComponents += $component.Name
    }
}
if ($missingVisualStudioComponents.Count -gt 0) {
    throw "Componentes ausentes no Visual Studio: $($missingVisualStudioComponents -join '; '). Abra o Visual Studio Installer, escolha Modificar e instale-os em Componentes individuais."
}
# O pacote MSI (res\msi do RustDesk, WiX 4) é compilado com o MSBuild do Visual Studio.
$msbuild = @(& $vswhere -latest -products * -requires Microsoft.Component.MSBuild -find "MSBuild\**\Bin\MSBuild.exe") | Select-Object -First 1
if ([string]::IsNullOrWhiteSpace($msbuild)) {
    throw "MSBuild do Visual Studio não encontrado; ele é necessário para gerar o pacote MSI."
}
$msbuild = $msbuild.Trim()

$windowsSdkIncludeRoot = Join-Path ${env:ProgramFiles(x86)} "Windows Kits\10\Include"
$windowsSdkVersion = Get-ChildItem -LiteralPath $windowsSdkIncludeRoot -Directory -ErrorAction SilentlyContinue |
    Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName "um\Windows.h") } |
    Sort-Object Name -Descending |
    Select-Object -First 1
if ($null -eq $windowsSdkVersion) {
    throw "Windows 10/11 SDK não encontrado. Instale um Windows SDK pelo Visual Studio Installer."
}
if (-not (Test-SymbolicLinkSupport -Root $CacheDirectory)) {
    throw "O Windows não permite criar links simbólicos. Ative o Modo de Desenvolvedor com 'start ms-settings:developers' e execute novamente."
}

if ($PreflightOnly) {
    Write-Host ""
    Write-Host "Preflight do BifrostRemote concluído."
    Write-Host "Fonte:         $sourceCommit"
    Write-Host "LLVM:          $clangVersion"
    Write-Host "Visual Studio: $visualStudioPath"
    Write-Host "MSVC v142:     disponível"
    Write-Host "CMake:         disponível"
    Write-Host "MSBuild:       $msbuild"
    Write-Host "Windows SDK:   $($windowsSdkVersion.Name)"
    Write-Host "Symlinks:      disponíveis"
    Write-Host "Executável:    BifrostRemote.exe"
    if ($serverConfigured) {
        Write-Host "Servidor:      $RendezvousServer (válido)"
    } else {
        Write-Host "Servidor:      não informado; obrigatório no build completo"
    }
    Write-Host "O preflight não compila o executável nem comprova a coexistência em execução."
    return
}

Set-EmbeddedServer -ConfigPath $hbbConfig -Server $RendezvousServer -Key $ServerKey

Write-Step "[1/8] Preparando o toolchain Rust"
Invoke-Native -FilePath $rustup -Arguments @(
    "toolchain", "install", $buildLock.RUST_TOOLCHAIN,
    "--profile", "minimal", "--component", "rustfmt"
)
$env:RUSTUP_TOOLCHAIN = $buildLock.RUST_TOOLCHAIN
$cargo = Require-Command "cargo.exe"

$cargoInstallRoot = Join-Path $CacheDirectory "cargo-tools"
New-Item -ItemType Directory -Path $cargoInstallRoot -Force | Out-Null
$env:CARGO_INSTALL_ROOT = $cargoInstallRoot
$env:PATH = "$(Join-Path $cargoInstallRoot 'bin');$env:PATH"

Install-CargoTool -Cargo $cargo -Package "cargo-expand" -Version $buildLock.CARGO_EXPAND_VERSION
Install-CargoTool -Cargo $cargo -Package "flutter_rust_bridge_codegen" -Version $buildLock.FLUTTER_RUST_BRIDGE_VERSION -ExtraArguments @("--features", "uuid")
$bridgeCodegen = Require-Command "flutter_rust_bridge_codegen.exe"

Write-Step "[2/8] Preparando os SDKs Flutter fixados"
$flutterBridgeRoot = Get-FlutterSdk `
    -Version $buildLock.FLUTTER_BRIDGE_VERSION `
    -Url $buildLock.FLUTTER_BRIDGE_URL `
    -Sha256 $buildLock.FLUTTER_BRIDGE_SHA256 `
    -CacheRoot $CacheDirectory
$flutterBuildRoot = Get-FlutterSdk `
    -Version $buildLock.FLUTTER_BUILD_VERSION `
    -Url $buildLock.FLUTTER_BUILD_URL `
    -Sha256 $buildLock.FLUTTER_BUILD_SHA256 `
    -CacheRoot $CacheDirectory

$bridgeFlutter = Join-Path $flutterBridgeRoot "bin\flutter.bat"
$buildFlutter = Join-Path $flutterBuildRoot "bin\flutter.bat"
# O flutter_rust_bridge_codegen abre um novo PowerShell e procura `flutter` no
# PATH durante a validação e a geração. Usar apenas o caminho absoluto em
# `flutter pub get` não torna o SDK visível para esse subprocesso.
$env:PATH = "$(Join-Path $flutterBridgeRoot 'bin');$env:PATH"

$pubspec = Join-Path $source "flutter\pubspec.yaml"
$pubspecLock = Join-Path $source "flutter\pubspec.lock"
$pubspecBytes = [IO.File]::ReadAllBytes($pubspec)
$pubspecLockBytes = if (Test-Path -LiteralPath $pubspecLock) { [IO.File]::ReadAllBytes($pubspecLock) } else { $null }
try {
    $pubspecText = [Text.Encoding]::UTF8.GetString($pubspecBytes)
    if ($pubspecText -notmatch 'extended_text: 14\.0\.0') {
        throw "Dependência extended_text esperada não foi encontrada no pubspec."
    }
    $pubspecText = $pubspecText -replace 'extended_text: 14\.0\.0', 'extended_text: 13.0.0'
    [IO.File]::WriteAllText($pubspec, $pubspecText, [Text.UTF8Encoding]::new($false))

    Write-Step "[3/8] Resolvendo dependências Dart (pub.dev e GitHub)"
    Write-Host "Na primeira execução esta etapa pode levar vários minutos. O modo detalhado mostrará a dependência em andamento."
    Push-Location (Join-Path $source "flutter")
    try {
        Invoke-Native -FilePath $bridgeFlutter -Arguments @("--verbose", "pub", "get")
    } finally {
        Pop-Location
    }

    Write-Step "[4/8] Gerando a ponte Rust/Flutter"
    Push-Location $source
    try {
        Invoke-Native -FilePath $bridgeCodegen -Arguments @(
            "--rust-input", ".\src\flutter_ffi.rs",
            "--dart-output", ".\flutter\lib\generated_bridge.dart",
            "--c-output", ".\flutter\macos\Runner\bridge_generated.h"
        )
        Copy-Item ".\flutter\macos\Runner\bridge_generated.h" ".\flutter\ios\Runner\bridge_generated.h" -Force
    } finally {
        Pop-Location
    }
} finally {
    [IO.File]::WriteAllBytes($pubspec, $pubspecBytes)
    if ($null -ne $pubspecLockBytes) {
        [IO.File]::WriteAllBytes($pubspecLock, $pubspecLockBytes)
    } elseif (Test-Path -LiteralPath $pubspecLock) {
        Remove-Item -LiteralPath $pubspecLock -Force
    }
}

Write-Step "[5/8] Preparando engine e artefatos Flutter para Windows"
$flutterPatch = Join-Path $source ".github\patches\flutter_3.24.4_dropdown_menu_enableFilter.diff"
if (Test-NativeSuccess -FilePath $git -Arguments @("-C", $flutterBuildRoot, "apply", "--check", $flutterPatch)) {
    Invoke-Native -FilePath $git -Arguments @("-C", $flutterBuildRoot, "apply", $flutterPatch)
} else {
    $alreadyApplied = Test-NativeSuccess -FilePath $git -Arguments @(
        "-C", $flutterBuildRoot, "apply", "--reverse", "--check", $flutterPatch
    )
    if (-not $alreadyApplied) {
        throw "Patch do Flutter 3.24.5 não pode ser aplicado nem já está aplicado."
    }
    Write-Host "Patch do Flutter 3.24.5 já estava aplicado; reutilizando o SDK em cache."
}

Invoke-Native -FilePath $buildFlutter -Arguments @("precache", "--windows")
$engineArchive = Join-Path $CacheDirectory "rustdesk-engine-windows-x64.zip"
Get-CheckedDownload `
    -Url $buildLock.RUSTDESK_ENGINE_URL `
    -Sha256 $buildLock.RUSTDESK_ENGINE_SHA256 `
    -Destination $engineArchive
$engineTemp = Join-Path $CacheDirectory "rustdesk-engine-extracted"
if (Test-Path -LiteralPath $engineTemp) {
    Remove-Item -LiteralPath $engineTemp -Recurse -Force
}
New-Item -ItemType Directory -Path $engineTemp | Out-Null
Expand-Archive -LiteralPath $engineArchive -DestinationPath $engineTemp
$engineTarget = Join-Path $flutterBuildRoot "bin\cache\artifacts\engine\windows-x64-release"
if (-not (Test-Path -LiteralPath $engineTarget)) {
    throw "Diretório do engine Flutter não encontrado: $engineTarget"
}
Copy-Item (Join-Path $engineTemp "*") $engineTarget -Recurse -Force

Write-Step "[6/8] Preparando dependências nativas com vcpkg"
$vcpkgRoot = Join-Path $CacheDirectory "vcpkg"
if (-not (Test-Path -LiteralPath (Join-Path $vcpkgRoot ".git"))) {
    Invoke-Native -FilePath $git -Arguments @("clone", "https://github.com/microsoft/vcpkg.git", $vcpkgRoot)
}
Invoke-Native -FilePath $git -Arguments @("-C", $vcpkgRoot, "fetch", "--depth", "1", "origin", $buildLock.VCPKG_COMMIT)
Invoke-Native -FilePath $git -Arguments @("-C", $vcpkgRoot, "checkout", "--detach", $buildLock.VCPKG_COMMIT)
Invoke-Native -FilePath (Join-Path $vcpkgRoot "bootstrap-vcpkg.bat")
$env:VCPKG_ROOT = $vcpkgRoot
$env:VCPKG_DEFAULT_HOST_TRIPLET = "x64-windows-static"
Push-Location $source
try {
    Invoke-Native -FilePath (Join-Path $vcpkgRoot "vcpkg.exe") -Arguments @(
        "install", "--triplet", "x64-windows-static",
        "--x-install-root=$(Join-Path $vcpkgRoot 'installed')"
    )
} finally {
    Pop-Location
}

$shimDirectory = Join-Path $CacheDirectory "shims"
New-Item -ItemType Directory -Path $shimDirectory -Force | Out-Null
Set-Content -LiteralPath (Join-Path $shimDirectory "python3.cmd") -Value "@`"$python`" %*" -Encoding Ascii
Set-Content -LiteralPath (Join-Path $shimDirectory "pip3.cmd") -Value "@`"$python`" -m pip %*" -Encoding Ascii
$env:PATH = "$(Join-Path $flutterBuildRoot 'bin');$shimDirectory;$env:PATH"

Write-Step "[7/8] Validando o ambiente Flutter e Visual Studio"
Invoke-Native -FilePath $buildFlutter -Arguments @("doctor", "-v")
Write-Step "[8/8] Compilando o executável Windows"
# O build.py renomeia o pacote com os.rename, que no Windows falha quando o
# artefato de um build anterior ainda existe. Removê-lo também garante que as
# verificações abaixo nunca inspecionem um pacote antigo.
$upstreamArtifact = Join-Path $source "rustdesk-$($upstreamLock.RUSTDESK_TAG)-install.exe"
if (Test-Path -LiteralPath $upstreamArtifact) {
    Remove-Item -LiteralPath $upstreamArtifact -Force
}
Push-Location $source
try {
    Invoke-Native -FilePath (Join-Path $shimDirectory "python3.cmd") -Arguments @(
        ".\build.py", "--portable", "--flutter"
    )
} finally {
    Pop-Location
}

if (-not (Test-Path -LiteralPath $upstreamArtifact)) {
    throw "Artefato esperado não foi gerado: $upstreamArtifact"
}
if ((Get-Item -LiteralPath $upstreamArtifact).Length -lt 1MB) {
    throw "Artefato gerado é pequeno demais para ser válido."
}

Write-Host ""
Write-Host "Verificando identidade e servidor do artefato..."
$releaseDirectory = Join-Path $source "flutter\build\windows\x64\runner\Release"
if (-not (Test-Path -LiteralPath (Join-Path $releaseDirectory "BifrostRemote.exe"))) {
    throw "BifrostRemote.exe não foi gerado em $releaseDirectory."
}
if (Test-Path -LiteralPath (Join-Path $releaseDirectory "rustdesk.exe")) {
    throw "rustdesk.exe ainda existe em $releaseDirectory; o pacote disputaria processos com o RustDesk oficial."
}
$coreLibrary = Join-Path $releaseDirectory "librustdesk.dll"
if (-not (Test-BinaryContains -Path $coreLibrary -Text $RendezvousServer) -or -not (Test-BinaryContains -Path $coreLibrary -Text $ServerKey)) {
    throw "O servidor ou a chave da BC2C não foram encontrados em librustdesk.dll."
}
if (Test-BinaryContains -Path $coreLibrary -Text "rs-ny.rustdesk.com") {
    throw "librustdesk.dll ainda contém o servidor público do RustDesk."
}
# O empacotador grava em texto puro o caminho de cada arquivo e o executável
# inicial; ele também define a pasta de extração em %LOCALAPPDATA%.
if (-not (Test-BinaryContains -Path $upstreamArtifact -Text ".\BifrostRemote.exe")) {
    throw "O pacote portátil não inicia BifrostRemote.exe."
}
if (Test-BinaryContains -Path $upstreamArtifact -Text ".\rustdesk.exe" -IgnoreCase) {
    throw "O pacote portátil ainda contém rustdesk.exe."
}
# Metadados padronizados (patch 0003): os antivírus comparam empresa, produto e
# nome original; um executável BifrostRemote assinado como Purslane/RustDesk
# parece disfarce.
foreach ($binary in @(
    @{ Path = (Join-Path $releaseDirectory "BifrostRemote.exe"); Description = "Acesso remoto BC2C" },
    @{ Path = $upstreamArtifact; Description = "Instalador do Acesso remoto BC2C" }
)) {
    $info = (Get-Item -LiteralPath $binary.Path).VersionInfo
    if ($info.CompanyName -ne "BC2C Tecnologia" -or $info.ProductName -ne "Bifrost Remote" -or $info.FileDescription -ne $binary.Description) {
        throw "Metadados inesperados em $($binary.Path): empresa '$($info.CompanyName)', produto '$($info.ProductName)', descrição '$($info.FileDescription)'."
    }
}

Write-Host ""
Write-Host "Gerando o pacote MSI..."
# Projeto res\msi do próprio RustDesk. O UpgradeCode é derivado do nome do
# executável: diferente do RustDesk oficial (os dois convivem) e igual entre as
# versões do BifrostRemote, para que uma GPO com versão nova atualize a anterior.
$expectedUpgradeCode = "{45801C06-9918-5F58-B1F2-314415FC21CE}"
$nuget = Join-Path $CacheDirectory "nuget-$($buildLock.NUGET_VERSION).exe"
Get-CheckedDownload -Url $buildLock.NUGET_URL -Sha256 $buildLock.NUGET_SHA256 -Destination $nuget
$msiProject = Join-Path $source "res\msi"
# preprocess.py reescreve res\msi; um build anterior na mesma fonte deixaria
# componentes duplicados.
Invoke-Native -FilePath $git -Arguments @("-C", $source, "checkout", "--", "res/msi")
Invoke-Native -FilePath $git -Arguments @("-C", $source, "clean", "-fdxq", "--", "res/msi")
Push-Location $msiProject
try {
    Invoke-Native -FilePath $python -Arguments @(
        ".\preprocess.py", "--app-name", "BifrostRemote", "--manufacturer", "BC2C Tecnologia",
        "--version", $upstreamLock.RUSTDESK_TAG, "--dist-dir", $releaseDirectory
    )
    Invoke-Native -FilePath $nuget -Arguments @("restore", "msi.sln")
    Invoke-Native -FilePath $msbuild -Arguments @(
        "msi.sln", "-p:Configuration=Release", "-p:Platform=x64", "-p:TargetVersion=Windows10"
    )
} finally {
    Pop-Location
}
$builtMsi = @(Get-ChildItem -LiteralPath (Join-Path $msiProject "Package\bin") -Recurse -Filter "Package.msi" |
    Where-Object { $_.FullName -match '\\Release\\en-us\\' }) | Select-Object -First 1
if ($null -eq $builtMsi) {
    throw "Package.msi não foi gerado."
}
$msiProductName = @(Get-MsiColumnValues -Path $builtMsi.FullName -Query "SELECT ``Value`` FROM ``Property`` WHERE ``Property``='ProductName'")
$msiUpgradeCode = @(Get-MsiColumnValues -Path $builtMsi.FullName -Query "SELECT ``Value`` FROM ``Property`` WHERE ``Property``='UpgradeCode'")
$msiFiles = @(Get-MsiColumnValues -Path $builtMsi.FullName -Query "SELECT ``FileName`` FROM ``File``")
if ($msiProductName -notcontains "BifrostRemote") {
    throw "O MSI não se chama BifrostRemote: $($msiProductName -join ', ')"
}
if ($msiUpgradeCode -notcontains $expectedUpgradeCode) {
    throw "UpgradeCode inesperado no MSI: $($msiUpgradeCode -join ', '); esperado $expectedUpgradeCode. Uma GPO não atualizaria a versão anterior."
}
if (-not ($msiFiles | Where-Object { $_ -match '(^|\|)BifrostRemote\.exe$' })) {
    throw "O MSI não contém BifrostRemote.exe."
}
if (-not ($msiFiles | Where-Object { $_ -match '(^|\|)librustdesk\.dll$' })) {
    throw "O MSI não contém librustdesk.dll."
}
if ($msiFiles | Where-Object { $_ -match '(^|\|)rustdesk\.exe$' }) {
    throw "O MSI ainda contém rustdesk.exe."
}

# Um nome terminado em install.exe faz o RustDesk abrir a tela de instalação,
# que também oferece "Executar sem instalar" para atendimentos pontuais. Se o
# navegador renomear o arquivo, ele abre a janela normal, que mostra o ID e
# também permite instalar.
$baseName = "bifrost-remote-$($upstreamLock.RUSTDESK_TAG)"
# O MSI é para distribuição por GPO em máquinas sem registro no Bifrost; o
# /suporte e a atualização automática usam só o artefato "install".
$artifacts = @(
    [PSCustomObject]@{ Name = "$baseName-install.exe"; Mode = "install"; Source = $upstreamArtifact },
    [PSCustomObject]@{ Name = "$baseName.msi"; Mode = "msi"; Source = $builtMsi.FullName }
)
foreach ($item in $artifacts) {
    $path = Join-Path $OutputDirectory $item.Name
    Copy-Item -LiteralPath $item.Source -Destination $path -Force
    $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    Set-Content -LiteralPath "$path.sha256" -Value "$hash  $($item.Name)" -Encoding Ascii
    $item | Add-Member -NotePropertyName Sha256 -NotePropertyValue $hash
}

$bifrostCommit = "unknown"
$bifrostDirty = $null
try {
    $revision = "$(& $git -C $clientDirectory rev-parse HEAD)".Trim()
    if ($LASTEXITCODE -eq 0 -and $revision) {
        $bifrostCommit = $revision
        $bifrostDirty = [bool](& $git -C $clientDirectory status --porcelain)
    }
} catch {
    Write-Host "Não foi possível identificar o commit do Bifrost: $($_.Exception.Message)"
}
$patches = @(Get-ChildItem -LiteralPath (Join-Path $clientDirectory "patches") -Filter "*.patch" | Sort-Object Name | ForEach-Object {
    [PSCustomObject]@{ name = $_.Name; sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant() }
})
$manifest = [ordered]@{
    product = "BifrostRemote"
    channel = "lab"
    architecture = "x64"
    executable = "BifrostRemote.exe"
    windowsService = "BifrostRemote"
    upstream = [ordered]@{
        tag = $upstreamLock.RUSTDESK_TAG
        commit = $upstreamLock.RUSTDESK_COMMIT
        hbbCommonCommit = $upstreamLock.HBB_COMMON_COMMIT
    }
    bifrost = [ordered]@{
        commit = $bifrostCommit
        dirty = $bifrostDirty
    }
    patches = $patches
    server = [ordered]@{ rendezvous = $RendezvousServer; publicKey = $ServerKey }
    signed = $false
    builtAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    msiUpgradeCode = $expectedUpgradeCode
    artifacts = @($artifacts | ForEach-Object { [ordered]@{ name = $_.Name; mode = $_.Mode; sha256 = $_.Sha256 } })
}
$manifestPath = Join-Path $OutputDirectory "$baseName.manifest.json"
[IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))

Write-Host ""
Write-Host "Build de laboratório concluído."
foreach ($item in $artifacts) {
    Write-Host "Artefato ($($item.Mode)): $(Join-Path $OutputDirectory $item.Name)"
    Write-Host "SHA-256:  $($item.Sha256)"
}
Write-Host "Manifesto: $manifestPath"
Write-Host "Servidor:  $RendezvousServer"
Write-Host "Os arquivos não possuem assinatura Authenticode. Publique em /suporte somente depois de testá-los."
