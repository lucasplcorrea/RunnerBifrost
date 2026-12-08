[CmdletBinding()]
param(
    # Fonte própria deste build: as etapas abaixo trocam o sciter-rs para a
    # variante x86 e editam Cargo.toml/Cargo.lock, o que quebraria o build
    # Flutter x64 na mesma pasta.
    [Parameter(Mandatory = $true)]
    [string]$SourceDirectory,

    [string]$OutputDirectory = (Join-Path $PSScriptRoot "..\artifacts"),

    [string]$CacheDirectory,

    # Servidor ID/relay da BC2C e chave pública do hbbs, como no build Flutter.
    [string]$RendezvousServer,

    [string]$ServerKey,

    [switch]$PreflightOnly
)

# BifrostRemote para Windows 7 / Server 2008 R2: interface sciter, 32 bits.
#
# O Flutter do RustDesk exige Windows 10; a variante sciter é a que o upstream
# ainda compila (job build-for-windows-sciter de flutter-build.yml) e roda no
# Windows 7. Este script reproduz esse job com os patches e a marca da BC2C:
# Rust nightly i686, vcpkg x86-windows-static, LLVM de 32 bits e o empacotador
# portátil. O resultado é um único -install.exe de 32 bits, que também roda em
# Windows x64 pelo WOW64. Não há MSI: a GPO continua usando o pacote x64.

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

. (Join-Path $PSScriptRoot "build-common.ps1")

$TargetTriple = "i686-pc-windows-msvc"
$VcpkgTriplet = "x86-windows-static"

function Get-PeHeader {
    param([Parameter(Mandatory = $true)][string]$Path)

    # Lê do cabeçalho PE a arquitetura e a versão mínima do Windows declarada
    # pelo linker (MajorSubsystemVersion.MinorSubsystemVersion).
    $stream = [IO.File]::OpenRead($Path)
    try {
        $reader = New-Object IO.BinaryReader($stream)
        $stream.Position = 0x3C
        $peOffset = $reader.ReadInt32()
        $stream.Position = $peOffset
        if ($reader.ReadUInt32() -ne 0x00004550) {
            throw "$Path não é um executável PE."
        }
        $machine = $reader.ReadUInt16()
        # Cabeçalho opcional: 20 bytes depois da assinatura; os campos de
        # versão do subsistema ficam no deslocamento 48 dele (PE32 e PE32+).
        $stream.Position = $peOffset + 4 + 20 + 48
        $subsystemMajor = $reader.ReadUInt16()
        $subsystemMinor = $reader.ReadUInt16()
        return [PSCustomObject]@{
            Machine = $machine
            Subsystem = [version]::new($subsystemMajor, $subsystemMinor)
        }
    } finally {
        $stream.Dispose()
    }
}

function Assert-Legacy32BitBinary {
    param([Parameter(Mandatory = $true)][string]$Path)

    $header = Get-PeHeader -Path $Path
    if ($header.Machine -ne 0x014C) {
        throw "$Path não é de 32 bits (machine 0x$('{0:X4}' -f $header.Machine))."
    }
    if ($header.Subsystem -gt [version]"6.1") {
        throw "$Path exige Windows $($header.Subsystem); o mínimo do pacote legado é 6.1 (Windows 7 / Server 2008 R2)."
    }
}

function Set-FileText {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Text
    )

    $current = [IO.File]::ReadAllText($Path)
    if ($current -cne $Text) {
        [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false))
    }
}

function Set-SciterCargoManifest {
    param([Parameter(Mandatory = $true)][string]$Path)

    # 1. sciter-rs: o ramo "dyn" só funciona em 64 bits; o upstream troca para
    #    "dyn_x86" no build de 32 bits.
    # 2. Metadados do executável: no build sciter o winres do pacote principal
    #    vai para BifrostRemote.exe, e não para librustdesk.dll como no Flutter.
    # O Git do Windows pode fazer checkout com CRLF; por isso (?=\r?$).
    $text = [IO.File]::ReadAllText($Path)
    $edits = @(
        @{
            Name = "sciter-rs"
            Pattern = '(?m)^sciter-rs = \{ git = "https://github\.com/rustdesk-org/rust-sciter", branch = "dyn(_x86)?" \}(?=\r?$)'
            Line = 'sciter-rs = { git = "https://github.com/rustdesk-org/rust-sciter", branch = "dyn_x86" }'
        },
        @{
            Name = "FileDescription"
            Pattern = '(?m)^FileDescription = "(Bifrost Remote - biblioteca|Acesso remoto BC2C)"(?=\r?$)'
            Line = 'FileDescription = "Acesso remoto BC2C"'
        },
        @{
            Name = "OriginalFilename"
            Pattern = '(?m)^OriginalFilename = "(librustdesk\.dll|BifrostRemote\.exe)"(?=\r?$)'
            Line = 'OriginalFilename = "BifrostRemote.exe"'
        }
    )
    foreach ($edit in $edits) {
        $found = [regex]::Matches($text, $edit.Pattern)
        if ($found.Count -ne 1) {
            throw "Entrada $($edit.Name) não encontrada exatamente uma vez em $Path."
        }
        $match = $found[0]
        $text = $text.Substring(0, $match.Index) + $edit.Line + $text.Substring($match.Index + $match.Length)
    }
    Set-FileText -Path $Path -Text $text
}

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw "Este build precisa ser executado em Windows."
}
if (-not [Environment]::Is64BitOperatingSystem) {
    throw "Use um Windows x64 para compilar; o pacote gerado é de 32 bits."
}
if ([string]::IsNullOrWhiteSpace($CacheDirectory)) {
    $CacheDirectory = Join-Path $env:LOCALAPPDATA "BifrostRemoteBuildSciter"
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

$sourceCommit = Assert-PreparedSource -Git $git -Source $source -ClientDirectory $clientDirectory -ExpectedCommit $upstreamLock.RUSTDESK_COMMIT
if (Test-Path -LiteralPath (Join-Path $source "flutter\build\windows")) {
    throw "A fonte $source já foi usada pelo build Flutter. Prepare uma fonte separada para o build sciter."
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

# O toolchain i686 roda os build scripts como processos de 32 bits; o bindgen
# carrega libclang.dll dentro deles, então o LLVM também precisa ser de 32 bits.
if (-not $env:LIBCLANG_PATH) {
    $defaultLlvm = Join-Path ${env:ProgramFiles(x86)} "LLVM\bin"
    if (Test-Path -LiteralPath (Join-Path $defaultLlvm "clang.exe")) {
        $env:LIBCLANG_PATH = $defaultLlvm
    } else {
        throw "Defina LIBCLANG_PATH para o diretório bin do LLVM $($buildLock.LLVM_VERSION) de 32 bits (LLVM-$($buildLock.LLVM_VERSION)-win32.exe)."
    }
}
$clang = Join-Path $env:LIBCLANG_PATH "clang.exe"
$libclang = Join-Path $env:LIBCLANG_PATH "libclang.dll"
if (-not (Test-Path -LiteralPath $clang) -or -not (Test-Path -LiteralPath $libclang)) {
    throw "clang.exe ou libclang.dll não encontrados em LIBCLANG_PATH=$env:LIBCLANG_PATH"
}
$clangVersion = (& $clang --version | Select-Object -First 1)
if ($clangVersion -notmatch [regex]::Escape($buildLock.LLVM_VERSION)) {
    throw "LLVM incompatível: $clangVersion; esperado $($buildLock.LLVM_VERSION)."
}
if ((Get-PeHeader -Path $libclang).Machine -ne 0x014C) {
    throw "libclang.dll em $env:LIBCLANG_PATH é de 64 bits; instale o LLVM $($buildLock.LLVM_VERSION) de 32 bits (win32)."
}

$vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
if (-not (Test-Path -LiteralPath $vswhere)) {
    throw "Visual Studio Installer não encontrado. Instale o Visual Studio 2022 com Desktop development with C++."
}
$visualStudioPath = @(& $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath) | Select-Object -First 1
if ([string]::IsNullOrWhiteSpace($visualStudioPath)) {
    throw "Visual Studio 2022 com o workload Desktop development with C++ não foi encontrado."
}
$visualStudioPath = $visualStudioPath.Trim()

if ($PreflightOnly) {
    Write-Host ""
    Write-Host "Preflight do BifrostRemote sciter (x86) concluído."
    Write-Host "Fonte:         $sourceCommit"
    Write-Host "LLVM:          $clangVersion (32 bits)"
    Write-Host "Visual Studio: $visualStudioPath"
    Write-Host "Toolchain:     $($buildLock.SCITER_RUST_TOOLCHAIN)-$TargetTriple"
    if ($serverConfigured) {
        Write-Host "Servidor:      $RendezvousServer (válido)"
    } else {
        Write-Host "Servidor:      não informado; obrigatório no build completo"
    }
    return
}

Set-EmbeddedServer -ConfigPath $hbbConfig -Server $RendezvousServer -Key $ServerKey

Write-Step "[1/6] Preparando o Rust $($buildLock.SCITER_RUST_TOOLCHAIN) de 32 bits"
# O sciter usa abi_thiscall, que só existe no nightly. Desde o rustup 1.29.1 um
# toolchain i686 em Windows x64 exige --force-non-host. O cargo e o rustc são
# chamados direto da pasta do toolchain, sem mudar o padrão do rustup da máquina.
$toolchain = "$($buildLock.SCITER_RUST_TOOLCHAIN)-$TargetTriple"
Invoke-Native -FilePath $rustup -Arguments @(
    "toolchain", "install", $toolchain,
    "--target", $TargetTriple, "--component", "rustfmt",
    "--profile", "minimal", "--no-self-update", "--force-non-host"
)
$rustupHome = "$(Get-NativeOutput -FilePath $rustup -Arguments @('show', 'home'))".Trim()
$toolchainBin = Join-Path $rustupHome "toolchains\$toolchain\bin"
$cargo = Join-Path $toolchainBin "cargo.exe"
$rustc = Join-Path $toolchainBin "rustc.exe"
if (-not (Test-Path -LiteralPath $cargo) -or -not (Test-Path -LiteralPath $rustc)) {
    throw "Toolchain $toolchain não encontrado em $toolchainBin."
}
$rustcHost = @(Get-NativeOutput -FilePath $rustc -Arguments @("-vV")) | Where-Object { $_ -like "host: *" }
if ("$rustcHost" -ne "host: $TargetTriple") {
    throw "O rustc em $toolchainBin não é $TargetTriple ($rustcHost)."
}
$env:PATH = "$toolchainBin;$env:PATH"
$env:RUSTC = $rustc

Write-Step "[2/6] Preparando dependências nativas com vcpkg ($VcpkgTriplet)"
$vcpkgRoot = Join-Path $CacheDirectory "vcpkg"
if (-not (Test-Path -LiteralPath (Join-Path $vcpkgRoot ".git"))) {
    Invoke-Native -FilePath $git -Arguments @("clone", "https://github.com/microsoft/vcpkg.git", $vcpkgRoot)
}
Invoke-Native -FilePath $git -Arguments @("-C", $vcpkgRoot, "fetch", "--depth", "1", "origin", $buildLock.VCPKG_COMMIT)
Invoke-Native -FilePath $git -Arguments @("-C", $vcpkgRoot, "checkout", "--detach", $buildLock.VCPKG_COMMIT)
Invoke-Native -FilePath (Join-Path $vcpkgRoot "bootstrap-vcpkg.bat")
$env:VCPKG_ROOT = $vcpkgRoot
$env:VCPKG_DEFAULT_HOST_TRIPLET = $VcpkgTriplet
Push-Location $source
try {
    Invoke-Native -FilePath (Join-Path $vcpkgRoot "vcpkg.exe") -Arguments @(
        "install", "--triplet", $VcpkgTriplet,
        "--x-install-root=$(Join-Path $vcpkgRoot 'installed')"
    )
} finally {
    Pop-Location
}

Write-Step "[3/6] Preparando a fonte para o sciter de 32 bits"
Push-Location $source
try {
    # Embute HTML, CSS e TIS da interface no executável (feature "inline").
    Invoke-Native -FilePath $python -Arguments @(".\res\inline-sciter.py")
    Set-SciterCargoManifest -Path (Join-Path $source "Cargo.toml")
    Invoke-Native -FilePath $cargo -Arguments @(
        "update", "-p", "sciter-rs", "--precise", $buildLock.SCITER_RS_COMMIT
    )
} finally {
    Pop-Location
}

Write-Step "[4/6] Compilando BifrostRemote (sciter, x86)"
Push-Location $source
try {
    Invoke-Native -FilePath $cargo -Arguments @(
        "build", "--locked", "--features", "inline,vram,hwcodec", "--release", "--bins"
    )
} finally {
    Pop-Location
}
$builtExe = Join-Path $source "target\release\rustdesk.exe"
if (-not (Test-Path -LiteralPath $builtExe)) {
    throw "O cargo não gerou $builtExe."
}

# A pasta inteira é copiada na instalação (XCOPY da pasta do executável), e o
# serviço aponta para <APP_NAME>.exe. Por isso o executável já sai renomeado.
$releaseDirectory = Join-Path $source "Release-sciter"
if (Test-Path -LiteralPath $releaseDirectory) {
    Remove-Item -LiteralPath $releaseDirectory -Recurse -Force
}
New-Item -ItemType Directory -Path $releaseDirectory | Out-Null
$clientExe = Join-Path $releaseDirectory "BifrostRemote.exe"
Copy-Item -LiteralPath $builtExe -Destination $clientExe
$sciterDll = Join-Path $CacheDirectory "sciter-x86.dll"
Get-CheckedDownload -Url $buildLock.SCITER_DLL_URL -Sha256 $buildLock.SCITER_DLL_SHA256 -Destination $sciterDll
Copy-Item -LiteralPath $sciterDll -Destination (Join-Path $releaseDirectory "sciter.dll")

Write-Host ""
Write-Host "Verificando identidade, arquitetura e servidor..."
foreach ($binary in @($clientExe, (Join-Path $releaseDirectory "sciter.dll"))) {
    Assert-Legacy32BitBinary -Path $binary
}
if (-not (Test-BinaryContains -Path $clientExe -Text $RendezvousServer) -or -not (Test-BinaryContains -Path $clientExe -Text $ServerKey)) {
    throw "O servidor ou a chave da BC2C não foram encontrados em BifrostRemote.exe."
}
if (Test-BinaryContains -Path $clientExe -Text "rs-ny.rustdesk.com") {
    throw "BifrostRemote.exe ainda contém o servidor público do RustDesk."
}

Write-Step "[5/6] Gerando o instalador portátil"
# Como no upstream, o empacotador sai sem as linhas de DPI do manifesto. A
# edição acontece depois da compilação do cliente, que mantém o manifesto
# original.
$manifestXml = Join-Path $source "res\manifest.xml"
$manifestLines = [IO.File]::ReadAllLines($manifestXml)
Set-FileText -Path $manifestXml -Text ((@($manifestLines | Where-Object { $_ -notmatch 'dpiAware' }) -join "`r`n") + "`r`n")
$packer = Join-Path $source "target\release\rustdesk-portable-packer.exe"
if (Test-Path -LiteralPath $packer) {
    Remove-Item -LiteralPath $packer -Force
}
Push-Location (Join-Path $source "libs\portable")
try {
    Invoke-Native -FilePath $python -Arguments @("-m", "pip", "install", "-r", "requirements.txt")
    Invoke-Native -FilePath $python -Arguments @(
        ".\generate.py", "-f", "../../Release-sciter/", "-o", ".", "-e", "../../Release-sciter/BifrostRemote.exe"
    )
} finally {
    Pop-Location
}
if (-not (Test-Path -LiteralPath $packer)) {
    throw "O empacotador não gerou $packer."
}
if ((Get-Item -LiteralPath $packer).Length -lt 1MB) {
    throw "O instalador gerado é pequeno demais para ser válido."
}
Assert-Legacy32BitBinary -Path $packer
if (-not (Test-BinaryContains -Path $packer -Text ".\BifrostRemote.exe")) {
    throw "O pacote portátil não inicia BifrostRemote.exe."
}
if (Test-BinaryContains -Path $packer -Text ".\rustdesk.exe" -IgnoreCase) {
    throw "O pacote portátil ainda contém rustdesk.exe."
}
foreach ($binary in @(
    @{ Path = $clientExe; Description = "Acesso remoto BC2C" },
    @{ Path = $packer; Description = "Instalador do Acesso remoto BC2C" }
)) {
    $info = (Get-Item -LiteralPath $binary.Path).VersionInfo
    if ($info.CompanyName -ne "BC2C Tecnologia" -or $info.ProductName -ne "Bifrost Remote" -or $info.FileDescription -ne $binary.Description) {
        throw "Metadados inesperados em $($binary.Path): empresa '$($info.CompanyName)', produto '$($info.ProductName)', descrição '$($info.FileDescription)'."
    }
}

Write-Step "[6/6] Gravando artefato e manifesto"
# O nome termina em install.exe para abrir a tela de instalação, como no x64.
$baseName = "bifrost-remote-$($upstreamLock.RUSTDESK_TAG)-legacy-x86"
$artifactName = "$baseName-install.exe"
$artifactPath = Join-Path $OutputDirectory $artifactName
Copy-Item -LiteralPath $packer -Destination $artifactPath -Force
$artifactHash = Write-ArtifactChecksum -Path $artifactPath

$provenance = Get-BuildProvenance -Git $git -ClientDirectory $clientDirectory
$manifest = [ordered]@{
    product = "BifrostRemote"
    channel = "lab"
    architecture = "x86"
    ui = "sciter"
    minimumWindows = "6.1"
    executable = "BifrostRemote.exe"
    windowsService = "BifrostRemote"
    upstream = [ordered]@{
        tag = $upstreamLock.RUSTDESK_TAG
        commit = $upstreamLock.RUSTDESK_COMMIT
        hbbCommonCommit = $upstreamLock.HBB_COMMON_COMMIT
    }
    bifrost = $provenance.Bifrost
    patches = $provenance.Patches
    toolchain = $toolchain
    sciter = [ordered]@{ rsCommit = $buildLock.SCITER_RS_COMMIT; dllSha256 = $buildLock.SCITER_DLL_SHA256 }
    server = [ordered]@{ rendezvous = $RendezvousServer; publicKey = $ServerKey }
    signed = $false
    builtAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    artifacts = @([ordered]@{ name = $artifactName; mode = "install"; sha256 = $artifactHash })
}
$manifestPath = Join-Path $OutputDirectory "$baseName.manifest.json"
[IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))

Write-Host ""
Write-Host "Build de laboratório (sciter x86) concluído."
Write-Host "Artefato:  $artifactPath"
Write-Host "SHA-256:   $artifactHash"
Write-Host "Manifesto: $manifestPath"
Write-Host "Servidor:  $RendezvousServer"
Write-Host "O arquivo não possui assinatura Authenticode. Teste no Windows 7 / Server 2008 R2 antes de publicar."
