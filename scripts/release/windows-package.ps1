# Упаковка wiki-mcp.exe в релизный ZIP (аналог package.sh для Windows).
#
#   powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File scripts/release/windows-package.ps1 [-Tag <tag>] -Binary <binary> -OutDir <out-dir>
#
# Без -Tag тег берётся из SOURCECRAFT_COMMIT_REF_NAME: строку script куба
# выполняет оболочка раннера (на Windows-раннере это bash из Git for Windows),
# поэтому подстановка переменных в самой строке зависела бы от оболочки.
#
# Создаёт <out-dir>\wiki-mcp-<tag>-windows-x86_64.zip с одним каталогом
# wiki-mcp-<tag>-windows-x86_64/: wiki-mcp.exe, README.md,
# LICENSE-MIT и LICENSE-APACHE. Имена в архиве — через `/` (ZipArchive, а не
# Compress-Archive: тот в Windows PowerShell 5.1 пишет `\`).
#
# Тег должен совпадать с версией workspace (как check-version.sh).
# В stdout печатает строку в формате sha256sum ("<sha256>  <имя архива>").
# Если задан SOURCECRAFT_OUTPUT (куб SourceCraft CI), дописывает туда
# SHA256=<sha256>: из этого значения задача публикации собирает SHA256SUMS.
[CmdletBinding()]
param(
  [string]$Tag = '',
  [Parameter(Mandatory = $true)][string]$Binary,
  [Parameter(Mandatory = $true)][string]$OutDir
)

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'
if (-not $Tag) { $Tag = [string]$env:SOURCECRAFT_COMMIT_REF_NAME }

function Write-Step([string]$Message) { [Console]::Error.WriteLine("==> $Message") }

$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$Platform = 'windows-x86_64'

if ($Tag -cnotmatch '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$') {
  throw "tag '$Tag' is not a release tag (vX.Y.Z or vX.Y.Z-pre expected)"
}
# Версия из секции [workspace.package] корневого Cargo.toml.
$version = $null
$inPackage = $false
foreach ($line in [IO.File]::ReadAllLines((Join-Path $Root 'Cargo.toml'))) {
  if ($line -match '^\[') { $inPackage = ($line -eq '[workspace.package]'); continue }
  if ($inPackage -and $line -match '^version\s*=\s*"([^"]*)"') { $version = $Matches[1]; break }
}
if (-not $version) { throw 'version in [workspace.package] of Cargo.toml was not found' }
if ("v$version" -cne $Tag) { throw "tag $Tag does not match the workspace version $version" }

$Binary = (Resolve-Path $Binary).Path
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path
$name = "wiki-mcp-$Tag-$Platform"
$archive = Join-Path $OutDir "$name.zip"
if (Test-Path $archive) { Remove-Item -Force $archive }

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$entries = [ordered]@{
  'wiki-mcp.exe'   = $Binary
  'README.md'      = Join-Path $Root 'README.md'
  'LICENSE-MIT'    = Join-Path $Root 'LICENSE-MIT'
  'LICENSE-APACHE' = Join-Path $Root 'LICENSE-APACHE'
}

Write-Step "Archive $archive"
$stream = [IO.File]::Open($archive, [IO.FileMode]::CreateNew)
try {
  $zip = New-Object System.IO.Compression.ZipArchive($stream, [IO.Compression.ZipArchiveMode]::Create)
  try {
    foreach ($entry in $entries.GetEnumerator()) {
      [IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
        $zip, $entry.Value, "$name/$($entry.Key)", [IO.Compression.CompressionLevel]::Optimal) | Out-Null
    }
  } finally {
    $zip.Dispose()
  }
} finally {
  $stream.Dispose()
}

# Проверка содержимого: ровно ожидаемые файлы, бинарник совпадает с исходным.
$zip = [IO.Compression.ZipFile]::OpenRead($archive)
try {
  $listing = @($zip.Entries | ForEach-Object { $_.FullName } | Sort-Object)
  $expected = @($entries.Keys | ForEach-Object { "$name/$_" } | Sort-Object)
  if (($listing -join "`n") -cne ($expected -join "`n")) {
    throw "unexpected archive contents:`n$($listing -join "`n")"
  }
  $exe = $zip.GetEntry("$name/wiki-mcp.exe")
  if ($exe.Length -ne (Get-Item $Binary).Length) { throw 'the binary in the archive differs from the built one' }
} finally {
  $zip.Dispose()
}

$sum = (Get-FileHash -Algorithm SHA256 -Path $archive).Hash.ToLowerInvariant()
Write-Step "sha256 $sum"
if ($env:SOURCECRAFT_OUTPUT) {
  [IO.File]::AppendAllText($env:SOURCECRAFT_OUTPUT, "SHA256=$sum`n", (New-Object System.Text.UTF8Encoding $false))
}
[Console]::Out.WriteLine("$sum  $name.zip")
