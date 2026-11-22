# Загрузка Windows-архива в черновик релиза на GitHub (аналог
# `github-release.sh <tag> <assets-dir> --no-publish` для Windows-раннера:
# там нет bash с jq, поэтому запросы — через System.Net.Http.HttpClient).
#
#   powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File scripts/release/windows-upload.ps1 [-Tag <tag>] -File <file> [-DryRun]
#
# Без -Tag тег берётся из SOURCECRAFT_COMMIT_REF_NAME (как в windows-package.ps1).
# -File — архив или каталог, где лежит wiki-mcp-<tag>-windows-x86_64.zip.
#
# Черновик уже создан шагом github-release.sh --prepare. Опубликованный
# релиз — выход 0 без изменений. Ассет с тем же именем — ошибка: значит,
# задачу перезапустили отдельно, и её сумма разойдётся с файлом в релизе;
# нужно перезапустить весь workflow (--prepare пересоздаст черновик).
# -DryRun: без GITHUB_RELEASE_TOKEN API не опрашивается, запросы только печатаются.
#
# Переменные окружения:
#   GITHUB_RELEASE_TOKEN  fine-grained токен GitHub (Contents: read and write).
#                         Читается только из окружения и остаётся в памяти
#                         процесса (заголовок HttpClient): в аргументах, файлах и логе его нет.
#   GITHUB_REPO           <org>/<repo> на GitHub (по умолчанию filipov-dev/wiki-mcp).
#   GITHUB_API_BASE       https://api.github.com (по умолчанию) или локальная заглушка
#   GITHUB_UPLOADS_BASE   https://uploads.github.com (по умолчанию) или локальная заглушка
#                         http://127.0.0.1:<порт>; другие адреса запрещены, чтобы
#                         токен не ушёл на чужой хост.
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
# Имя уходит в query string загрузки: только безопасные символы (как в github-release.sh).
if ($name -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*$') { throw "invalid asset name: $name" }
$size = (Get-Item $File).Length

$githubRepo = if ($env:GITHUB_REPO) { $env:GITHUB_REPO } else { 'filipov-dev/wiki-mcp' }
if ($githubRepo -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') { throw 'GITHUB_REPO must look like <org>/<repo>' }
function Get-Base([string]$Variable, [string]$Default) {
  $value = [Environment]::GetEnvironmentVariable($Variable)
  $base = if ($value) { $value.TrimEnd('/') } else { $Default }
  if ($base -cne $Default -and $base -cnotmatch '^http://(127\.0\.0\.1|localhost):[0-9]+$') {
    throw "${Variable}: only $Default and a local stub http://127.0.0.1:<port> are allowed"
  }
  return $base
}
$apiBase = Get-Base 'GITHUB_API_BASE' 'https://api.github.com'
$uploadsBase = Get-Base 'GITHUB_UPLOADS_BASE' 'https://uploads.github.com'
$repoPath = "/repos/$githubRepo"

$token = $env:GITHUB_RELEASE_TOKEN
if (-not $token) {
  if (-not $DryRun) { throw 'GITHUB_RELEASE_TOKEN is not set' }
  Write-Step "-DryRun without GITHUB_RELEASE_TOKEN: the API is not queried"
  Write-Info "DRY-RUN: GET $repoPath/releases?per_page=100"
  Write-Info "DRY-RUN: POST $uploadsBase$repoPath/releases/<draft id>/assets?name=$name (application/zip, $size bytes)"
  exit 0
}

# HttpClient в Windows PowerShell 5.1 (.NET Framework) по умолчанию может не
# включать TLS 1.2.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.Net.Http
$client = New-Object System.Net.Http.HttpClient
$client.Timeout = [TimeSpan]::FromMinutes(15)
$client.DefaultRequestHeaders.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $token)
$client.DefaultRequestHeaders.Accept.ParseAdd('application/vnd.github+json')
$client.DefaultRequestHeaders.Add('X-GitHub-Api-Version', '2022-11-28')
# Без User-Agent API GitHub отвечает 403.
$client.DefaultRequestHeaders.UserAgent.ParseAdd('wiki-mcp-release')

function Get-ApiError($Response, [string]$Body) {
  $msg = ''
  try {
    $json = $Body | ConvertFrom-Json
    if ($json.PSObject.Properties['message']) { $msg = [string]$json.message }
  } catch {
    $msg = ''
  }
  if (-not $msg) { $msg = if ($Body.Length -gt 500) { $Body.Substring(0, 500) } else { $Body } }
  return "HTTP $([int]$Response.StatusCode) $msg"
}

try {
  Write-Step "Release $Tag in github.com/$githubRepo ($apiBase)"
  # Черновик не виден по /releases/tags/<tag>: релизы тега ищутся в списке.
  $releases = @()
  for ($page = 1; ; $page++) {
    $url = "$apiBase$repoPath/releases?per_page=100&page=$page"
    for ($attempt = 1; ; $attempt++) {
      try {
        $resp = $client.GetAsync($url).GetAwaiter().GetResult()
        break
      } catch {
        # Повторяется только чтение: повтор POST мог бы загрузить ассет дважды.
        if ($attempt -ge 3) { throw }
        Write-Info "GET failed ($($_.Exception.Message)), retrying"
        Start-Sleep -Seconds 2
      }
    }
    $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    if ([int]$resp.StatusCode -ne 200) { throw "GET $repoPath/releases: $(Get-ApiError $resp $body)" }
    # Windows PowerShell 5.1 отдаёт JSON-массив одним объектом: foreach его разворачивает.
    $count = 0
    foreach ($r in ($body | ConvertFrom-Json)) {
      $count++
      if ([string]$r.tag_name -ceq $Tag) { $releases += $r }
    }
    if ($count -lt 100) { break }
  }
  if (@($releases | Where-Object { -not $_.draft }).Count -gt 0) {
    Write-Step "Release $Tag is already published, nothing to do"
    exit 0
  }
  $drafts = @($releases | Where-Object { $_.draft })
  if ($drafts.Count -eq 0) { throw "release draft $Tag does not exist: it is created by github-release.sh --prepare" }
  $draft = $drafts[0]
  $id = [string]$draft.id
  if ($id -cnotmatch '^[0-9]+$') { throw "unexpected draft id '$id'" }
  Write-Info "draft id: $id"
  $assets = @()
  if ($draft.PSObject.Properties['assets'] -and $draft.assets) {
    $assets = @($draft.assets | ForEach-Object { [string]$_.name })
  }
  if ($assets -ccontains $name) {
    throw "asset $name is already in the draft: rerun the whole workflow, --prepare recreates the draft"
  }

  Write-Step "Uploading $name ($size bytes)"
  $uploadPath = "$repoPath/releases/$id/assets?name=$name"
  $fileStream = [IO.File]::OpenRead($File)
  try {
    $content = New-Object System.Net.Http.StreamContent($fileStream)
    $content.Headers.ContentType = New-Object System.Net.Http.Headers.MediaTypeHeaderValue('application/zip')
    $content.Headers.ContentLength = $size
    $resp = $client.PostAsync("$uploadsBase$uploadPath", $content).GetAwaiter().GetResult()
    $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
  } finally {
    $fileStream.Dispose()
  }
  if ([int]$resp.StatusCode -ne 201) { throw "POST ${uploadPath}: $(Get-ApiError $resp $body)" }
  $asset = $body | ConvertFrom-Json
  if ([string]$asset.name -cne $name) { throw "after uploading $name the API returned asset '$($asset.name)'" }
  if ([int64]$asset.size -ne $size) { throw "size of $name on GitHub ($($asset.size)) differs from the file ($size)" }
  Write-Step 'Upload finished, the release is published by a separate task'
} finally {
  $client.Dispose()
}
