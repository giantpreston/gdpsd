[CmdletBinding()]
param(
    [ValidateSet('native', 'linux-x86_64', 'windows-x86_64')]
    [string]$Target = 'native',
    [switch]$InstallToolchain
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$hostTarget = if ($env:OS -eq 'Windows_NT') { 'windows-x86_64' } else { 'linux-x86_64' }
if ($Target -eq 'native') { $Target = $hostTarget }
$crossCompile = $Target -ne $hostTarget
$dub = Get-Command dub -ErrorAction SilentlyContinue
if (-not $dub) {
    throw 'DUB is required. Install DMD or LDC with DUB, then rerun this script.'
}

function Install-Ldc {
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    if (-not $winget) { throw 'Automatic LDC installation requires winget and 7-Zip.' }

    $sevenZipCommand = Get-Command 7z.exe -ErrorAction SilentlyContinue
    if ($sevenZipCommand) {
        $sevenZipPath = $sevenZipCommand.Source
    } else {
        & $winget.Source install --id 7zip.7zip --exact --silent `
            --accept-package-agreements --accept-source-agreements
        if ($LASTEXITCODE -ne 0) { throw 'winget could not install 7-Zip.' }
        $sevenZipPath = @(
            (Join-Path $env:ProgramFiles '7-Zip\7z.exe'),
            (Join-Path $env:LOCALAPPDATA 'Programs\7-Zip\7z.exe')
        ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
        if (-not $sevenZipPath) { throw '7-Zip was installed, but 7z.exe was not found.' }
    }

    $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/ldc-developers/ldc/releases/latest'
    $asset = $release.assets | Where-Object { $_.name -match '^ldc2-.*-windows-x64\.7z$' } | Select-Object -First 1
    if (-not $asset -or -not $asset.digest.StartsWith('sha256:')) {
        throw 'The latest official LDC release does not contain a verifiable Windows x64 archive.'
    }

    $installRoot = Join-Path $env:LOCALAPPDATA ("gdpsd\toolchains\ldc-" + $release.tag_name)
    New-Item -ItemType Directory -Force -Path $installRoot | Out-Null
    $work = Join-Path $env:TEMP ("gdpsd-ldc-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $work | Out-Null
    try {
        $archive = Join-Path $work $asset.name
        Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $archive
        $actualDigest = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualDigest -ne $asset.digest.Substring('sha256:'.Length).ToLowerInvariant()) {
            throw 'The downloaded LDC archive did not match its published SHA-256 digest.'
        }
        & $sevenZipPath x $archive "-o$installRoot" -y | Out-Null
        if ($LASTEXITCODE -ne 0) { throw '7-Zip could not extract the LDC archive.' }
    } finally {
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
    }

    $ldc = Get-ChildItem -LiteralPath $installRoot -Filter ldc2.exe -File -Recurse |
        Select-Object -First 1
    if (-not $ldc) { throw "LDC was extracted, but ldc2.exe was not found under $installRoot." }
    return $ldc.FullName
}

function Resolve-Ldc {
    if ($env:LDC2 -and (Test-Path -LiteralPath $env:LDC2 -PathType Leaf)) { return $env:LDC2 }
    $command = Get-Command ldc2 -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    if (-not $InstallToolchain) {
        throw 'LDC2 is required for cross-compiling. Rerun with -InstallToolchain to install it.'
    }
    $answer = Read-Host 'Install LDC2 from the official release now? [y/N]'
    if ($answer -notmatch '^(y|yes)$') { throw 'LDC2 installation was declined.' }
    return Install-Ldc
}

$oldDflags = $env:DFLAGS
Push-Location $root
try {
    $compiler = 'dmd'
    if ($crossCompile) {
        $compiler = Resolve-Ldc
        $triple = $env:LDC_TARGET_TRIPLE
        if (-not $triple) {
            $triple = if ($Target -eq 'linux-x86_64') {
                'x86_64-unknown-linux-gnu'
            } else {
                'x86_64-w64-windows-gnu'
            }
        }
        $targetCC = $env:LDC_CC
        if (-not $targetCC) {
            throw 'Set LDC_CC to the target C compiler or a wrapper for it.'
        }
        $sysroot = $env:LDC_SYSROOT
        if (-not $sysroot) {
            $probe = & $targetCC -print-sysroot 2>$null
            if ($LASTEXITCODE -eq 0) { $sysroot = ($probe | Select-Object -First 1).ToString().Trim() }
        }
        if (-not $sysroot -or -not (Test-Path -LiteralPath $sysroot -PathType Container)) {
            throw 'Set LDC_SYSROOT to an existing target sysroot. The script does not install Linux sysroots on Windows.'
        }

        $flags = @(
            '-O', '-release', '-boundscheck=off',
            "-mtriple=$triple", "-gcc=`"$targetCC`"", "-L--sysroot=`"$sysroot`"",
            '-L-lsqlite3', '-L-lssl', '-L-lcrypto', '-L-lz'
        )
        if ($Target -eq 'windows-x86_64') { $flags += @('-L-lws2_32', '-L-lcrypt32') }
        if ($oldDflags) { $flags += $oldDflags }
        $env:DFLAGS = $flags -join ' '
    } else {
        $compilerCommand = Get-Command dmd -ErrorAction SilentlyContinue
        if (-not $compilerCommand) {
            $compiler = Resolve-Ldc
        } else {
            $compiler = $compilerCommand.Source
        }
    }

    $output = Join-Path $root (Join-Path 'build' $Target)
    New-Item -ItemType Directory -Force -Path $output | Out-Null
    $args = @(
        'build', '--config=' + $(if ($crossCompile) { 'cross' } else { 'application' }),
        '--compiler=' + $compiler, '--arch=x86_64', '--build=release', '--dest=' + $output
    )
    if ($crossCompile) {
        $coreConfig = if ($Target -eq 'linux-x86_64') { 'epoll' } else { 'winapi' }
        $tlsConfig = if ($Target -eq 'linux-x86_64') { 'openssl' } else { 'openssl-3.0' }
        $args += @(
            '--override-config=d2sqlite3/without-lib',
            '--override-config=vibe-core/' + $coreConfig,
            '--override-config=vibe-stream:tls/' + $tlsConfig,
            '--override-config=openssl/library-manual-link',
            '--override-config=openssl-static/none'
        )
    }
    & $dub.Source @args
    if ($LASTEXITCODE -ne 0) { throw "DUB build failed with exit code $LASTEXITCODE." }

    $expectedName = if ($Target -eq 'windows-x86_64') { 'gdpsd.exe' } else { 'gdpsd' }
    $expected = Join-Path $output $expectedName
    if (-not (Test-Path -LiteralPath $expected -PathType Leaf)) {
        $alternateName = if ($expectedName -eq 'gdpsd.exe') { 'gdpsd' } else { 'gdpsd.exe' }
        $alternate = Join-Path $output $alternateName
        if (-not (Test-Path -LiteralPath $alternate -PathType Leaf)) {
            throw "DUB succeeded, but the gdpsd executable was not found in $output."
        }
        Move-Item -LiteralPath $alternate -Destination $expected
    }
    Write-Host "Built $Target executable: $expected"
} finally {
    if ($null -eq $oldDflags) { Remove-Item Env:DFLAGS -ErrorAction SilentlyContinue }
    else { $env:DFLAGS = $oldDflags }
    Pop-Location
}
