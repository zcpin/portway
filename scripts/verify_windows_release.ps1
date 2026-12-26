param(
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory)][string]$BuildName,
    [Parameter(Mandatory)][string]$BuildNumber,
    [string]$Dist = (Join-Path $PSScriptRoot '../dist')
)

$ErrorActionPreference = 'Stop'
$setup = Join-Path $Dist "portway-setup-$Version.exe"
$portable = Join-Path $Dist "portway-portable-$Version.zip"
$bundle = Join-Path $PSScriptRoot '../client/build/windows/x64/runner/Release'

# Renaming an old installer or ZIP must not be enough to produce release checksums.
$installer = (Get-Item -LiteralPath $setup).VersionInfo
if ($installer.ProductVersion.Trim() -cne $Version) { throw 'Installer version mismatch' }
$daemonVersion = & (Join-Path $bundle 'portway-daemon.exe') -version
if ($LASTEXITCODE -ne 0 -or $daemonVersion -cne $Version) { throw 'Daemon version mismatch' }
foreach ($info in @($installer, (Get-Item -LiteralPath (Join-Path $bundle 'portway.exe')).VersionInfo)) {
    $actual = '{0}.{1}.{2}.{3}' -f $info.FileMajorPart, $info.FileMinorPart, $info.FileBuildPart, $info.FilePrivatePart
    if ($actual -cne "$BuildName.$BuildNumber") { throw "Build version mismatch: $actual" }
}

$manifest = Get-Content -LiteralPath (Join-Path $bundle 'portway-portable.json') -Raw -Encoding UTF8 | ConvertFrom-Json
if ($manifest.version -cne $Version) { throw 'Portable manifest version mismatch' }
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::OpenRead($portable)
try {
    foreach ($entry in $zip.Entries) {
        if ($entry.FullName.Contains('\')) { throw 'Portable ZIP must use forward slashes' }
    }
    foreach ($name in @('portway.exe', 'portway-daemon.exe', 'portway-portable.json', 'data/app.so', 'portway.dll')) {
        $entry = $zip.GetEntry("./$name")
        if (-not $entry) { $entry = $zip.GetEntry($name) }
        if (-not $entry) { throw "Missing portable file: $name" }
        $stream = $entry.Open()
        try {
            $actual = (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash
        } finally {
            $stream.Dispose()
        }
        if ($actual -cne (Get-FileHash -LiteralPath (Join-Path $bundle $name) -Algorithm SHA256).Hash) {
            throw "Portable file differs from build: $name"
        }
    }
} finally {
    $zip.Dispose()
}

Get-FileHash -LiteralPath $setup, $portable -Algorithm SHA256 |
    ForEach-Object { '{0}  {1}' -f $_.Hash.ToLowerInvariant(), [IO.Path]::GetFileName($_.Path) } |
    Out-File -LiteralPath (Join-Path $Dist 'SHA256SUMS-windows') -Encoding ascii
