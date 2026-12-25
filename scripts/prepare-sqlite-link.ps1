$ErrorActionPreference = 'Stop'

$root = Resolve-Path (Join-Path $PSScriptRoot '..')
$selections = Get-Content (Join-Path $root 'dub.selections.json') -Raw | ConvertFrom-Json
$sqliteVersion = $selections.versions.d2sqlite3
if (-not $sqliteVersion) {
    throw 'd2sqlite3 version is missing from dub.selections.json'
}

$source = Join-Path $env:LOCALAPPDATA "dub\packages\d2sqlite3\$sqliteVersion\d2sqlite3\lib\win64"
$target = Join-Path $root '.dub\sqlite-link'
foreach ($filename in @('sqlite3.lib', 'sqlite3.dll')) {
    $sourceFile = Join-Path $source $filename
    if (-not (Test-Path $sourceFile -PathType Leaf)) {
        throw "Required SQLite library file not found: $sourceFile"
    }
    New-Item -ItemType Directory -Force -Path $target | Out-Null
    Copy-Item -LiteralPath $sourceFile -Destination (Join-Path $target $filename) -Force
}
