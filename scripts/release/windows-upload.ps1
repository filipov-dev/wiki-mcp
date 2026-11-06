# Загрузка Windows-архива в черновик релиза публичного репозитория (аналог
# `publish-release.sh <tag> <assets-dir> --no-publish` для Windows-раннера:
# там нет bash с jq, поэтому запросы — через System.Net.Http.HttpClient).
#
#   powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File scripts/release/windows-upload.ps1 [-Tag <tag>] -File <file> [-DryRun]
#
# Без -Tag тег берётся из SOURCECRAFT_COMMIT_REF_NAME (как в windows-package.ps1).
# -File — архив или каталог, где лежит wiki-mcp-<tag>-windows-x86_64.zip.
#
# Черновик уже создан шагом publish-release.sh --prepare. Опубликованный
# релиз — выход 0 без изменений. Ассет с тем же именем — ошибка: значит,
# задачу перезапустили отдельно, и её сумма разойдётся с файлом в релизе;
# нужно перезапустить весь workflow (--prepare пересоздаст черновик).
# -DryRun: без PUBLIC_REPO_TOKEN API не опрашивается, запросы только печатаются.
#
# Переменные окружения:
#   PUBLIC_REPO_TOKEN  персональный токен SourceCraft с ролью maintainer в публичном
#                      репозитории. Читается только из окружения и остаётся в памяти
#                      процесса (заголовок HttpClient): в аргументах, файлах и логе его нет.
#   PUBLIC_REPO        <org>/<repo> публичного репозитория (по умолчанию
#                      filipov-dev/wiki-mcp).
#   RELEASE_API_BASE   адрес API (по умолчанию https://api.sourcecraft.tech) или
#                      локальная заглушка http://127.0.0.1:<порт>; другие адреса
#                      запрещены, чтобы токен не ушёл на чужой хост.
[CmdletBinding()]
param(
  [string]$Tag = '',
  [Parameter(Mandatory = $true)][string]$File,
  [switch]$DryRun
)

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'
if (-not $Tag) { $Tag = [string]$env:SOURCECRAFT_COMMIT_REF_NAME }

function Write-Step([string]$Message) { [Console]::Error.WriteLine("==> $Message") }
function Write-Info([string]$Message) { [Console]::Error.WriteLine("    $Message") }

if ($Tag -cnotmatch '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$') {
  throw "tag '$Tag' is not a release tag (vX.Y.Z or vX.Y.Z-pre expected)"
}
$File = (Resolve-Path $File).Path
# Каталог — значит, архив этого тега из windows-package.ps1.
if (Test-Path -PathType Container $File) {
  $File = Join-Path $File "wiki-mcp-$Tag-windows-x86_64.zip"
  if (-not (Test-Path -PathType Leaf $File)) { throw "archive not found: $File" }
}
$name = [IO.Path]::GetFileName($File)
# Имя уходит в multipart-поле: только безопасные символы (как в publish-release.sh).
if ($name -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*$') { throw "invalid asset name: $name" }

$publicRepo = if ($env:PUBLIC_REPO) { $env:PUBLIC_REPO } else { 'filipov-dev/wiki-mcp' }
if ($publicRepo -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') { throw 'PUBLIC_REPO must look like <org>/<repo>' }
$apiBase = if ($env:RELEASE_API_BASE) { $env:RELEASE_API_BASE.TrimEnd('/') } else { 'https://api.sourcecraft.tech' }
if ($apiBase -cne 'https://api.sourcecraft.tech' -and $apiBase -cnotmatch '^http://(127\.0\.0\.1|localhost):[0-9]+$') {
  throw 'RELEASE_API_BASE: only https://api.sourcecraft.tech and a local stub http://127.0.0.1:<port> are allowed'
}
$tagPath = "/repos/$publicRepo/releases/tag/$Tag"

$token = $env:PUBLIC_REPO_TOKEN
if (-not $token) {
  if (-not $DryRun) { throw 'PUBLIC_REPO_TOKEN is not set' }
  Write-Step "-DryRun without PUBLIC_REPO_TOKEN: the API is not queried"
  Write-Info "DRY-RUN: GET $tagPath"
  Write-Info "DRY-RUN: POST $tagPath/attachments (multipart: name=$name, file=@$name;type=application/zip, $((Get-Item $File).Length) bytes)"
  exit 0
}

# HttpClient в Windows PowerShell 5.1 (.NET Framework) по умолчанию может не
# включать TLS 1.2.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.Net.Http
$client = New-Object System.Net.Http.HttpClient
$client.Timeout = [TimeSpan]::FromMinutes(15)
$client.DefaultRequestHeaders.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $token)
$client.DefaultRequestHeaders.Accept.ParseAdd('application/json')

function Get-ApiError($Response, [string]$Body) {
  $msg = ''
  try {
    $json = $Body | ConvertFrom-Json
    $msg = (@($json.error_code, $json.message) | Where-Object { $_ }) -join ': '
  } catch {
    $msg = ''
  }
  if (-not $msg) { $msg = if ($Body.Length -gt 500) { $Body.Substring(0, 500) } else { $Body } }
  return "HTTP $([int]$Response.StatusCode) $msg"
}

try {
  Write-Step "Release $Tag in $publicRepo ($apiBase)"
  $release = $null
  for ($attempt = 1; ; $attempt++) {
    try {
      $resp = $client.GetAsync("$apiBase$tagPath").GetAwaiter().GetResult()
      break
    } catch {
      # Повторяется только чтение: повтор POST мог бы загрузить ассет дважды.
      if ($attempt -ge 3) { throw }
      Write-Info "GET failed ($($_.Exception.Message)), retrying"
      Start-Sleep -Seconds 2
    }
  }
  $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
  switch ([int]$resp.StatusCode) {
    200 { $release = $body | ConvertFrom-Json }
    404 { throw "release draft $Tag does not exist: it is created by publish-release.sh --prepare" }
    default { throw "GET ${tagPath}: $(Get-ApiError $resp $body)" }
  }
  $status = [string]$release.status
  Write-Info "status: $status"
  switch ($status) {
    'published' { Write-Step "Release $Tag is already published, nothing to do"; exit 0 }
    'draft' { }
    'discarded' { throw "release $Tag is discarded; delete it manually to release again" }
    default { throw "unknown release status '$status'" }
  }
  $assets = @()
  if ($release.PSObject.Properties['assets'] -and $release.assets) {
    $assets = @($release.assets | ForEach-Object { [string]$_.name })
  }
  if ($assets -ccontains $name) {
    throw "asset $name is already in the draft: rerun the whole workflow, --prepare recreates the draft"
  }

  $size = (Get-Item $File).Length
  Write-Step "Uploading $name ($size bytes)"
  # Поля multipart — как у `curl -F name=<имя> -F file=@<файл>;type=application/zip`:
  # Content-Disposition задаётся явно, с именами в кавычках и без filename*.
  $form = New-Object System.Net.Http.MultipartFormDataContent
  $nameContent = New-Object System.Net.Http.StringContent($name)
  $nameContent.Headers.ContentType = $null
  $nameContent.Headers.ContentDisposition = New-Object System.Net.Http.Headers.ContentDispositionHeaderValue('form-data')
  $nameContent.Headers.ContentDisposition.Name = '"name"'
  $form.Add($nameContent)
  $fileStream = [IO.File]::OpenRead($File)
  try {
    $fileContent = New-Object System.Net.Http.StreamContent($fileStream)
    $fileContent.Headers.ContentType = New-Object System.Net.Http.Headers.MediaTypeHeaderValue('application/zip')
    $fileContent.Headers.ContentDisposition = New-Object System.Net.Http.Headers.ContentDispositionHeaderValue('form-data')
    $fileContent.Headers.ContentDisposition.Name = '"file"'
    $fileContent.Headers.ContentDisposition.FileName = "`"$name`""
    $form.Add($fileContent)
    $resp = $client.PostAsync("$apiBase$tagPath/attachments", $form).GetAwaiter().GetResult()
    $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
  } finally {
    $fileStream.Dispose()
    $form.Dispose()
  }
  if ([int]$resp.StatusCode -notin 200, 201) { throw "POST $tagPath/attachments: $(Get-ApiError $resp $body)" }
  $asset = $body | ConvertFrom-Json
  if ([string]$asset.name -cne $name) { throw "after uploading $name the API returned asset '$($asset.name)'" }
  if ($asset.PSObject.Properties['link'] -and $asset.link) { Write-Info "link: $($asset.link)" }
  Write-Step 'Upload finished, the release is published by a separate task'
} finally {
  $client.Dispose()
}
