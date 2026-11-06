# Проверка релизных шагов Windows без сети и настоящего токена.
#
#   powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File scripts/ci/windows-release-test.ps1 <binary>
#
#   1. scripts/release/windows-package.ps1 с тегом v<версия workspace>: ZIP,
#      строка SHA256=<сумма> в SOURCECRAFT_OUTPUT, распакованный бинарник
#      запускается.
#   2. scripts/release/windows-upload.ps1 -DryRun без токена.
#   3. scripts/release/windows-upload.ps1 против локальной заглушки API.
#      Заглушка — TcpListener на 127.0.0.1 в фоновом задании (HttpListener без
#      прав администратора требует резервирования URL). Она отвечает черновиком
#      релиза на GET и принимает multipart POST вложения, а скрипт проверяет,
#      что запросы пришли с заголовком Authorization, полями name и file и
#      содержимым архива.
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$Binary)

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'

function Write-Step([string]$Message) { [Console]::Error.WriteLine("==> $Message") }

# Дочерний PowerShell-скрипт. Его stderr в Windows PowerShell 5.1 приходит как
# ErrorRecord: строки печатаются как есть, решает только код выхода. stdout
# возвращается вызывающему.
function Invoke-Script([string]$Path, [string[]]$Arguments) {
  $saved = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $out = & powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Path @Arguments 2>&1 | ForEach-Object {
      if ($_ -is [System.Management.Automation.ErrorRecord]) {
        [Console]::Error.WriteLine($_.Exception.Message)
      } else {
        $_
      }
    }
    $code = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $saved
  }
  if ($code -ne 0) { throw "$Path exited with code $code" }
  return $out
}

$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$Binary = (Resolve-Path $Binary).Path
$version = $null
$inPackage = $false
foreach ($line in [IO.File]::ReadAllLines((Join-Path $Root 'Cargo.toml'))) {
  if ($line -match '^\[') { $inPackage = ($line -eq '[workspace.package]'); continue }
  if ($inPackage -and $line -match '^version\s*=\s*"([^"]*)"') { $version = $Matches[1]; break }
}
if (-not $version) { throw 'version in [workspace.package] of Cargo.toml was not found' }
$Tag = "v$version"

$Work = Join-Path ([IO.Path]::GetTempPath()) "wiki-mcp-release-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $Work | Out-Null
$dummyToken = "upload-test-$([guid]::NewGuid().ToString('N'))"

# --- Упаковка ------------------------------------------------------------------
Write-Step "windows-package.ps1 $Tag"
$outputFile = Join-Path $Work 'cube-output'
$savedOutput = $env:SOURCECRAFT_OUTPUT
$savedRef = $env:SOURCECRAFT_COMMIT_REF_NAME
# Тег — из SOURCECRAFT_COMMIT_REF_NAME, как в задаче release-windows-x86_64.
$env:SOURCECRAFT_COMMIT_REF_NAME = $Tag
$env:SOURCECRAFT_OUTPUT = $outputFile
try {
  $line = Invoke-Script (Join-Path $Root 'scripts\release\windows-package.ps1') @('-Binary', $Binary, '-OutDir', (Join-Path $Work 'dist'))
} finally {
  $env:SOURCECRAFT_OUTPUT = $savedOutput
  $env:SOURCECRAFT_COMMIT_REF_NAME = $savedRef
}
$name = "wiki-mcp-$Tag-windows-x86_64.zip"
$Zip = Join-Path $Work "dist\$name"
$sum = (Get-FileHash -Algorithm SHA256 -Path $Zip).Hash.ToLowerInvariant()
if ("$line".Trim() -cne "$sum  $name") { throw "unexpected windows-package.ps1 output: '$line'" }
if ((Get-Content -Raw $outputFile) -cne "SHA256=$sum`n") { throw 'SOURCECRAFT_OUTPUT does not contain SHA256=<sum>' }
Expand-Archive -Path $Zip -DestinationPath (Join-Path $Work 'unpacked')
$unpacked = Join-Path $Work "unpacked\wiki-mcp-$Tag-windows-x86_64\wiki-mcp.exe"
$reported = & $unpacked --version
if ($LASTEXITCODE -ne 0 -or "$reported" -cne "wiki-mcp $version") { throw "unpacked binary: '$reported'" }
Write-Step "$name ok: $sum, unpacked binary reports '$reported'"

# --- Загрузка: -DryRun ---------------------------------------------------------
$savedToken = $env:PUBLIC_REPO_TOKEN
$savedBase = $env:RELEASE_API_BASE
$env:PUBLIC_REPO_TOKEN = $null
Invoke-Script (Join-Path $Root 'scripts\release\windows-upload.ps1') @('-Tag', $Tag, '-File', $Zip, '-DryRun') | Out-Null
$env:PUBLIC_REPO_TOKEN = $savedToken

# --- Загрузка в заглушку API ----------------------------------------------------
$stub = Start-Job -ArgumentList $Work, $Tag, $name -ScriptBlock {
  param($Dir, $Tag, $Name)
  $ErrorActionPreference = 'Stop'
  # Порт 0: свободный порт выбирает система, номер передаётся через файл.
  $listener = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
  $listener.Start()
  [IO.File]::WriteAllText((Join-Path $Dir 'port.tmp'), [string]([Net.IPEndPoint]$listener.LocalEndpoint).Port)
  Move-Item (Join-Path $Dir 'port.tmp') (Join-Path $Dir 'port')
  $deadline = (Get-Date).AddSeconds(120)
  try {
    for ($i = 0; $i -lt 2 -and (Get-Date) -lt $deadline; ) {
      if (-not $listener.Pending()) { Start-Sleep -Milliseconds 100; continue }
      $client = $listener.AcceptTcpClient()
      $i++
      try {
        $net = $client.GetStream()
        $net.ReadTimeout = 30000
        # Заголовки — до пустой строки, затем тело по Content-Length.
        $head = New-Object System.Collections.Generic.List[byte]
        while (-not ($head.Count -ge 4 -and $head[$head.Count - 4] -eq 13 -and $head[$head.Count - 3] -eq 10 -and
            $head[$head.Count - 2] -eq 13 -and $head[$head.Count - 1] -eq 10)) {
          $b = $net.ReadByte()
          if ($b -lt 0) { throw 'connection closed in headers' }
          $head.Add([byte]$b)
        }
        $headText = [Text.Encoding]::ASCII.GetString($head.ToArray())
        $length = 0
        if ($headText -match '(?im)^Content-Length:\s*(\d+)') { $length = [int]$Matches[1] }
        if ($headText -match '(?im)^Expect:\s*100-continue') {
          $cont = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 100 Continue`r`n`r`n")
          $net.Write($cont, 0, $cont.Length)
        }
        $body = New-Object byte[] $length
        $read = 0
        while ($read -lt $length) {
          $n = $net.Read($body, $read, $length - $read)
          if ($n -le 0) { throw 'connection closed in body' }
          $read += $n
        }
        [IO.File]::WriteAllText((Join-Path $Dir "request$i.head"), $headText)
        [IO.File]::WriteAllBytes((Join-Path $Dir "request$i.body"), $body)
        $requestLine = ($headText -split "`r`n")[0]
        if ($requestLine -ceq "GET /repos/filipov-dev/wiki-mcp/releases/tag/$Tag HTTP/1.1") {
          $status = '200 OK'
          $json = '{"tag":"' + $Tag + '","status":"draft","assets":[{"name":"other-asset.tar.gz"}]}'
        } elseif ($requestLine -ceq "POST /repos/filipov-dev/wiki-mcp/releases/tag/$Tag/attachments HTTP/1.1") {
          $status = '201 Created'
          $json = '{"name":"' + $Name + '","link":"https://example.invalid/attachments/1"}'
        } else {
          $status = '404 Not Found'
          $json = '{"error_code":"NOT_FOUND","message":"unexpected request"}'
        }
        $payload = [Text.Encoding]::UTF8.GetBytes($json)
        $resp = [Text.Encoding]::ASCII.GetBytes(
          "HTTP/1.1 $status`r`nContent-Type: application/json`r`nContent-Length: $($payload.Length)`r`nConnection: close`r`n`r`n")
        $net.Write($resp, 0, $resp.Length)
        $net.Write($payload, 0, $payload.Length)
        $net.Flush()
      } finally {
        $client.Close()
      }
    }
  } finally {
    $listener.Stop()
  }
}

try {
  $portFile = Join-Path $Work 'port'
  for ($i = 0; $i -lt 150 -and -not (Test-Path $portFile); $i++) { Start-Sleep -Milliseconds 200 }
  if (-not (Test-Path $portFile)) {
    Receive-Job $stub -ErrorAction Continue
    throw 'the API stub did not start'
  }
  $port = [int](Get-Content -Raw $portFile)

  Write-Step "windows-upload.ps1 against the stub on 127.0.0.1:$port"
  $env:PUBLIC_REPO_TOKEN = $dummyToken
  $env:RELEASE_API_BASE = "http://127.0.0.1:$port"
  # Как в задаче release-windows-x86_64: тег из окружения, -File — каталог с архивом.
  $env:SOURCECRAFT_COMMIT_REF_NAME = $Tag
  Invoke-Script (Join-Path $Root 'scripts\release\windows-upload.ps1') @('-File', (Join-Path $Work 'dist')) | Out-Null
  $env:SOURCECRAFT_COMMIT_REF_NAME = $savedRef

  Wait-Job $stub -Timeout 30 | Out-Null
  Receive-Job $stub

  $get = Get-Content -Raw (Join-Path $Work 'request1.head')
  $post = Get-Content -Raw (Join-Path $Work 'request2.head')
  foreach ($h in $get, $post) {
    if ($h -notmatch "(?m)^Authorization: Bearer $dummyToken\r?$") { throw "request without the Authorization header:`n$h" }
  }
  if ($post -notmatch '(?im)^Content-Type: multipart/form-data; boundary=') { throw "POST is not multipart:`n$post" }

  $body = [IO.File]::ReadAllBytes((Join-Path $Work 'request2.body'))
  $text = [Text.Encoding]::GetEncoding(28591).GetString($body)
  if ($text -notmatch "Content-Disposition: form-data; name=`"name`"\r\n(?:[^\r\n]+\r\n)*\r\n$([regex]::Escape($name))\r\n") {
    throw 'multipart field name is missing or wrong'
  }
  if ($text -notmatch "Content-Disposition: form-data; name=`"file`"; filename=`"$([regex]::Escape($name))`"") {
    throw 'multipart field file is missing or wrong'
  }
  if ($text -notmatch '(?i)Content-Type: application/zip') { throw 'multipart file part is not application/zip' }
  $zipBytes = [IO.File]::ReadAllBytes($Zip)
  $zipText = [Text.Encoding]::GetEncoding(28591).GetString($zipBytes)
  if ($text.IndexOf($zipText, [StringComparison]::Ordinal) -lt 0) { throw 'the archive bytes are not in the multipart body' }
  Write-Step 'Upload request is correct: Authorization header, name and file fields, archive bytes'
} finally {
  $env:PUBLIC_REPO_TOKEN = $savedToken
  $env:RELEASE_API_BASE = $savedBase
  $env:SOURCECRAFT_COMMIT_REF_NAME = $savedRef
  Stop-Job $stub -ErrorAction SilentlyContinue
  Remove-Job $stub -Force -ErrorAction SilentlyContinue
  Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue
}
