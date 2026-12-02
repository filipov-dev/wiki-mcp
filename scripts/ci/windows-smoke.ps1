# Проверка собранного wiki-mcp.exe на Windows-раннере (аналог
# scripts/ci/musl-smoke.sh и scripts/ci/http-serve-smoke.sh).
#
#   powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File scripts/ci/windows-smoke.ps1 <binary>
#
#   - бинарник запускается: --version, --help, auth --help, serve --help;
#   - профиль без токена: auth status показывает «Token: not found» и завершается
#     ошибкой с причинами, serve — понятной ошибкой без паники и без вывода
#     в stdout;
#   - serve --http-config на loopback: /health, 401 без токена, 400 без организации,
#     MCP initialize и tools/list с фиктивным OAuth-токеном (хранилище токенов
#     не нужно);
#   - токен в Windows Credential Manager: auth login --token-stdin --skip-check
#     сохраняет тестовое значение, запись видна через CredReadW в том виде,
#     который пишет keyring (generic credential "<профиль>.dev.filipov.wiki-mcp",
#     пароль в UTF-16); повторный login заменяет значение; auth status видит
#     токен и организацию и не печатает значение; serve отвечает на MCP
#     initialize и tools/list через stdio (с профилем только для чтения без
#     пишущих инструментов; с удалённым флагом — только подсказка; с правом
#     удаления в profiles.toml — с ними, одобрения на Windows нет; с правом
#     записи — без удаляющих); auth logout --forget удаляет запись и профиль.
#
# Если у сеанса входа раннера нет хранилища учётных данных (служба или задача
# планировщика без сохранённого пароля: CredWrite возвращает
# ERROR_NO_SUCH_LOGON_SESSION, 1312), шаги с Credential Manager пропускаются с
# предупреждением: это настройка раннера, у пользователя в обычном сеансе
# хранилище есть. Проверки без токена выполняются и в этом случае.
#
# Скрытый ввод (auth login без --token-stdin) здесь не проверяется: он читает
# токен из консоли (CONIN$), а токен из переменных окружения сервер не
# принимает намеренно. Токен и ID организации — фиктивные значения, к Wiki
# API скрипт не обращается: MCP-сессия не вызывает инструменты.
# Профили — во временном каталоге (WIKI_MCP_CONFIG_DIR).
#
# Скрипт совместим с Windows PowerShell 5.1 и PowerShell 7. Файл сохранён
# в UTF-8 с BOM: без BOM Windows PowerShell 5.1 читает его в кодировке ANSI.
# Сообщения в лог — на английском: кодировка консоли раннера заранее неизвестна.
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$Binary)

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-Step([string]$Message) { [Console]::Error.WriteLine("==> $Message") }
function Write-Info([string]$Message) { [Console]::Error.WriteLine("    $Message") }

$Binary = (Resolve-Path $Binary).Path
$Service = 'dev.filipov.wiki-mcp'
$SmokeProfile = "windows-smoke-$PID"
$Target = "$SmokeProfile.$Service"
$ProbeTarget = "$SmokeProfile-probe.$Service"
$Token = "windows-smoke-dummy-$([guid]::NewGuid().ToString('N'))"
$Token2 = "windows-smoke-dummy2-$([guid]::NewGuid().ToString('N'))"
$OrgId = '12345'

$Work = Join-Path ([IO.Path]::GetTempPath()) "wiki-mcp-smoke-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $Work | Out-Null
$env:WIKI_MCP_CONFIG_DIR = Join-Path $Work 'config'
$ProfilesFile = Join-Path $env:WIKI_MCP_CONFIG_DIR 'profiles.toml'

# Generic credential через advapi32: тот же формат, что у keyring (windows-native).
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class SmokeCred {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct CREDENTIAL {
        public int Flags;
        public int Type;
        public string TargetName;
        public string Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public int CredentialBlobSize;
        public IntPtr CredentialBlob;
        public int Persist;
        public int AttributeCount;
        public IntPtr Attributes;
        public string TargetAlias;
        public string UserName;
    }

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredWriteW(ref CREDENTIAL credential, int flags);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredReadW(string target, int type, int flags, out IntPtr credential);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredDeleteW(string target, int type, int flags);
    [DllImport("advapi32.dll")]
    private static extern void CredFree(IntPtr buffer);

    private const int CRED_TYPE_GENERIC = 1;
    private const int CRED_PERSIST_ENTERPRISE = 3;
    private const int ERROR_NOT_FOUND = 1168;

    public static void Write(string target, string user, string password) {
        byte[] blob = Encoding.Unicode.GetBytes(password);
        IntPtr ptr = Marshal.AllocHGlobal(blob.Length);
        try {
            Marshal.Copy(blob, 0, ptr, blob.Length);
            CREDENTIAL cred = new CREDENTIAL();
            cred.Type = CRED_TYPE_GENERIC;
            cred.TargetName = target;
            cred.UserName = user;
            cred.Comment = "wiki-mcp windows smoke test";
            cred.CredentialBlobSize = blob.Length;
            cred.CredentialBlob = ptr;
            cred.Persist = CRED_PERSIST_ENTERPRISE;
            if (!CredWriteW(ref cred, 0)) {
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            }
        } finally {
            Marshal.FreeHGlobal(ptr);
        }
    }

    // Пароль записи (UTF-16, как пишет keyring) или null, если записи нет.
    public static string Read(string target) {
        IntPtr ptr;
        if (!CredReadW(target, CRED_TYPE_GENERIC, 0, out ptr)) {
            int err = Marshal.GetLastWin32Error();
            if (err == ERROR_NOT_FOUND) {
                return null;
            }
            throw new System.ComponentModel.Win32Exception(err);
        }
        try {
            CREDENTIAL cred = (CREDENTIAL)Marshal.PtrToStructure(ptr, typeof(CREDENTIAL));
            byte[] blob = new byte[cred.CredentialBlobSize];
            if (cred.CredentialBlobSize > 0) {
                Marshal.Copy(cred.CredentialBlob, blob, 0, cred.CredentialBlobSize);
            }
            return Encoding.Unicode.GetString(blob);
        } finally {
            CredFree(ptr);
        }
    }

    public static bool Exists(string target) {
        return Read(target) != null;
    }

    public static void Delete(string target) {
        if (!CredDeleteW(target, CRED_TYPE_GENERIC, 0)) {
            int err = Marshal.GetLastWin32Error();
            if (err != ERROR_NOT_FOUND) {
                throw new System.ComponentModel.Win32Exception(err);
            }
        }
    }
}
'@

# Запуск бинарника: код выхода, stdout и stderr. Если задан $Stdin, он пишется
# во ввод процесса (без BOM), затем stdin закрывается.
function Invoke-Bin([string[]]$Arguments, [string]$Stdin = $null) {
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $Binary
  $psi.Arguments = ($Arguments -join ' ')
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding $false
  $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding $false
  $p = [System.Diagnostics.Process]::Start($psi)
  $out = $p.StandardOutput.ReadToEndAsync()
  $err = $p.StandardError.ReadToEndAsync()
  if ($Stdin) {
    # Свой writer без BOM: StandardInput .NET Framework при UTF-8 консоли пишет BOM.
    $writer = New-Object System.IO.StreamWriter($p.StandardInput.BaseStream, (New-Object System.Text.UTF8Encoding $false))
    $writer.Write("$Stdin`n")
    $writer.Close()
  } else {
    $p.StandardInput.Close()
  }
  if (-not $p.WaitForExit(60000)) {
    $p.Kill()
    throw "wiki-mcp $($psi.Arguments): timed out"
  }
  $p.WaitForExit()
  return [pscustomobject]@{ Code = $p.ExitCode; Out = $out.Result; Err = $err.Result; All = "$($out.Result)`n$($err.Result)" }
}

# MCP-сессия через stdio: initialize, initialized, tools/list. Пауза перед
# закрытием stdin даёт серверу ответить: на EOF он завершается. stdout и
# stderr читаются асинхронно: ответ tools/list больше буфера канала.
# $Extra — дополнительные аргументы serve.
function Invoke-McpSession([string[]]$Extra = @()) {
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $Binary
  $psi.Arguments = ((@('serve', '--profile', $SmokeProfile) + $Extra) -join ' ')
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding $false
  $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding $false
  $p = [System.Diagnostics.Process]::Start($psi)
  $out = $p.StandardOutput.ReadToEndAsync()
  $err = $p.StandardError.ReadToEndAsync()
  $stdin = New-Object System.IO.StreamWriter($p.StandardInput.BaseStream, (New-Object System.Text.UTF8Encoding $false))
  $stdin.NewLine = "`n"
  try {
    $stdin.WriteLine('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"windows-smoke","version":"0"}}}')
    $stdin.Flush()
    Start-Sleep -Seconds 1
    $stdin.WriteLine('{"jsonrpc":"2.0","method":"notifications/initialized"}')
    $stdin.WriteLine('{"jsonrpc":"2.0","id":2,"method":"tools/list"}')
    $stdin.Flush()
    Start-Sleep -Seconds 3
  } catch {
    # Сервер мог завершиться раньше (например, без токена): stdin уже закрыт.
    Write-Info "stdin: $($_.Exception.Message)"
  } finally {
    try { $stdin.Close() } catch { Write-Info "stdin close: $($_.Exception.Message)" }
  }
  if (-not $p.WaitForExit(30000)) {
    $p.Kill()
    throw 'serve did not exit after stdin was closed'
  }
  $p.WaitForExit()
  return [pscustomobject]@{ Code = $p.ExitCode; Out = $out.Result; Err = $err.Result; All = "$($out.Result)`n$($err.Result)" }
}

Add-Type -AssemblyName System.Net.Http

# JSON-RPC запрос к HTTP-серверу. $Auth — значение Authorization («OAuth <токен>»),
# $OrgHeader — значение X-Org-Id; пустые — без заголовка.
function Send-McpHttp([System.Net.Http.HttpClient]$Client, [string]$Url, [string]$Body, [string]$Auth, [string]$OrgHeader) {
  $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, $Url)
  $req.Content = New-Object System.Net.Http.StringContent($Body, (New-Object System.Text.UTF8Encoding $false), 'application/json')
  $null = $req.Headers.TryAddWithoutValidation('Accept', 'application/json, text/event-stream')
  $null = $req.Headers.TryAddWithoutValidation('MCP-Protocol-Version', '2025-06-18')
  if ($Auth) { $null = $req.Headers.TryAddWithoutValidation('Authorization', $Auth) }
  if ($OrgHeader) { $null = $req.Headers.TryAddWithoutValidation('X-Org-Id', $OrgHeader) }
  $resp = $Client.SendAsync($req).GetAwaiter().GetResult()
  return [pscustomobject]@{
    Status = [int]$resp.StatusCode
    Body   = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
  }
}

# serve --http-config на свободном порту loopback. Токен и организация — фиктивные:
# initialize и tools/list к Wiki API не обращаются.
function Invoke-HttpSmoke {
  $listener = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
  $listener.Start()
  $port = $listener.LocalEndpoint.Port
  $listener.Stop()
  $base = "http://127.0.0.1:$port"
  $config = Join-Path $Work 'http.toml'
  [IO.File]::WriteAllText($config, "listen = `"127.0.0.1:$port`"`n", (New-Object System.Text.UTF8Encoding $false))

  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $Binary
  $psi.Arguments = "serve --http-config `"$config`""
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding $false
  $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding $false
  $p = [System.Diagnostics.Process]::Start($psi)
  $out = $p.StandardOutput.ReadToEndAsync()
  $err = $p.StandardError.ReadToEndAsync()
  $client = New-Object System.Net.Http.HttpClient
  $client.Timeout = [TimeSpan]::FromSeconds(30)
  try {
    $ready = $false
    for ($i = 0; $i -lt 60 -and -not $p.HasExited; $i++) {
      try {
        $health = $client.GetAsync("$base/health").GetAwaiter().GetResult()
        if ($health.IsSuccessStatusCode) { $ready = $true; break }
      } catch {
        Write-Verbose "health: $($_.Exception.Message)"
      }
      Start-Sleep -Milliseconds 500
    }
    if (-not $ready) { throw "the HTTP server did not answer $base/health" }

    $init = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"windows-smoke","version":"0"}}}'
    $r = Send-McpHttp $client "$base/mcp" $init '' $OrgId
    if ($r.Status -ne 401) { throw "the HTTP server without a token: HTTP $($r.Status), 401 expected" }

    $r = Send-McpHttp $client "$base/mcp" $init "OAuth $Token" ''
    if ($r.Status -ne 400 -or $r.Body -notmatch 'missing_organization') {
      throw "the HTTP server without an organization: HTTP $($r.Status), 400 missing_organization expected: $($r.Body)"
    }

    $r = Send-McpHttp $client "$base/mcp" $init "OAuth $Token" $OrgId
    if ($r.Status -ne 200 -or $r.Body -notmatch '"serverInfo"') { throw "the HTTP server initialize: HTTP $($r.Status): $($r.Body)" }
    if ($r.Body.Contains($Token)) { throw 'the HTTP server returned the token value' }

    $r = Send-McpHttp $client "$base/mcp" '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' "OAuth $Token" $OrgId
    if ($r.Status -ne 200 -or $r.Body -notmatch '"get_page"') { throw "the HTTP server tools/list: HTTP $($r.Status): $($r.Body)" }
    if ($r.Body.Contains($Token)) { throw 'the HTTP server returned the token value' }
    # В HTTP-режиме у сервера нет доступа к файлам машины клиента: файловых
    # аргументов (как в scripts/ci/http-smoke.sh) в схемах инструментов нет.
    if ($r.Body -match '"save_to"') { throw 'the HTTP server tools/list has file arguments' }
    Write-Info "tools/list: $(([regex]::Matches($r.Body, '"name":"[a-z0-9_]+"')).Count) tools"
  } finally {
    $client.Dispose()
    if (-not $p.HasExited) { $p.Kill() }
    $null = $p.WaitForExit(10000)
    $log = "$($out.Result)`n$($err.Result)"
    if ($log -match 'panicked') { [Console]::Error.WriteLine($log); throw 'the HTTP server: panic' }
    if ($log.Contains($Token)) { throw 'the HTTP server logged the token value' }
    # stdout в HTTP-режиме не используется.
    if ($out.Result.Trim()) { throw "the HTTP server wrote to stdout: $($out.Result)" }
  }
}

function Assert-NoPanic($Result, [string]$What) {
  if ($Result.All -match 'panicked') {
    [Console]::Error.WriteLine($Result.All)
    throw "${What}: panic"
  }
}

function Assert-NoToken($Result, [string]$What) {
  if ($Result.All.Contains($Token) -or $Result.All.Contains($Token2)) { throw "${What} printed the token value" }
}

function Assert-Match($Result, [string]$Pattern, [string]$What) {
  if ($Result.All -notmatch $Pattern) {
    [Console]::Error.WriteLine($Result.All)
    throw "${What}: output does not match '$Pattern'"
  }
}

# Проверки без сохранённого токена: по ним видно, что пользователь без профиля
# получает понятные сообщения, а не панику.
function Test-WithoutToken {
  Write-Step 'auth status without a token: the report and an error are expected'
  $r = Invoke-Bin @('auth', 'status', '--skip-check', '--profile', $SmokeProfile)
  Assert-NoPanic $r 'auth status'
  if ($r.Code -eq 0) { [Console]::Error.WriteLine($r.All); throw 'auth status succeeded without a token' }
  Assert-Match $r 'Token:\s+not found' 'auth status without a token'
  Assert-Match $r 'Settings:\s+none' 'auth status without a token'
  Assert-Match $r 'is not ready: no token in the system keychain; no organization' 'auth status without a token'

  Write-Step 'serve without a token: a clear error is expected'
  $r = Invoke-McpSession
  Assert-NoPanic $r 'serve'
  if ($r.Code -eq 0) { throw 'serve started without a token' }
  if ($r.Err -notmatch "no Wiki token is stored for profile ``$SmokeProfile``") {
    [Console]::Error.WriteLine($r.Err)
    throw 'serve exited without the expected error'
  }
  if ($r.Out.Trim()) { throw "serve wrote to stdout without an MCP session: $($r.Out)" }
  Write-Info $r.Err.Trim()
}

try {
  Write-Step "$Binary"
  Write-Step '--version'
  $r = Invoke-Bin @('--version')
  if ($r.Code -ne 0 -or $r.Out -notmatch '^wiki-mcp \d+\.\d+\.\d+') { throw "--version: code $($r.Code), output '$($r.Out)'" }
  Write-Info $r.Out.Trim()

  foreach ($help in @(@('--help'), @('auth', '--help'), @('auth', 'login', '--help'), @('serve', '--help'), @('connect', '--help'))) {
    Write-Step ($help -join ' ')
    $r = Invoke-Bin $help
    Assert-NoPanic $r ($help -join ' ')
    if ($r.Code -ne 0 -or -not $r.Out.Trim()) { throw "$($help -join ' '): code $($r.Code)" }
  }

  if ([SmokeCred]::Exists($Target)) { [SmokeCred]::Delete($Target) }
  Test-WithoutToken

  Write-Step 'serve --http-config: health, 401 without a token, 400 without an organization, MCP initialize and tools/list'
  Invoke-HttpSmoke

  Write-Step 'Credential Manager: is it available in this logon session?'
  try {
    [SmokeCred]::Write($ProbeTarget, $SmokeProfile, 'probe')
    [SmokeCred]::Delete($ProbeTarget)
  } catch {
    $inner = $_.Exception.InnerException
    if ($inner -is [System.ComponentModel.Win32Exception] -and $inner.NativeErrorCode -eq 1312) {
      Write-Step ('WARNING: Credential Manager is not available in the logon session of the runner ' +
        '(ERROR_NO_SUCH_LOGON_SESSION). Run the runner service under the user account with its ' +
        'password stored to test it. Skipping auth login, auth status, stdio serve and auth logout with a stored token.')
      Write-Step 'Done: the binary runs, the HTTP server answers; Credential Manager was not tested'
      return
    }
    throw
  }

  Write-Step 'auth login --token-stdin --skip-check'
  $r = Invoke-Bin @('auth', 'login', '--token-stdin', '--skip-check', '--profile', $SmokeProfile, '--org-id', $OrgId) $Token
  Assert-NoPanic $r 'auth login'
  Assert-NoToken $r 'auth login'
  if ($r.Code -ne 0) { [Console]::Error.WriteLine($r.All); throw "auth login: code $($r.Code)" }
  Assert-Match $r 'Token saved in the system keychain' 'auth login'
  if ([SmokeCred]::Read($Target) -cne $Token) { throw "Credential Manager has no entry $Target with the stored token" }

  Write-Step 'Profile without the token'
  if (-not (Test-Path $ProfilesFile)) { throw "auth login did not write $ProfilesFile" }
  $profiles = Get-Content -Raw $ProfilesFile
  if ($profiles -notmatch "id = `"$OrgId`"") { [Console]::Error.WriteLine($profiles); throw 'the profile has no organization' }
  if ($profiles.Contains($Token)) { throw 'profiles.toml contains the token value' }

  Write-Step 'auth login --token-stdin replaces the token'
  $r = Invoke-Bin @('auth', 'login', '--token-stdin', '--skip-check', '--profile', $SmokeProfile) $Token2
  Assert-NoPanic $r 'auth login'
  Assert-NoToken $r 'auth login'
  if ($r.Code -ne 0) { [Console]::Error.WriteLine($r.All); throw "auth login (replace): code $($r.Code)" }
  Assert-Match $r 'Token replaced in the system keychain' 'auth login (replace)'
  if ([SmokeCred]::Read($Target) -cne $Token2) { throw 'Credential Manager does not have the new token' }

  Write-Step 'auth status --skip-check'
  $r = Invoke-Bin @('auth', 'status', '--skip-check', '--profile', $SmokeProfile)
  Assert-NoPanic $r 'auth status'
  Assert-NoToken $r 'auth status'
  if ($r.Code -ne 0) { [Console]::Error.WriteLine($r.All); throw "auth status: code $($r.Code)" }
  Assert-Match $r 'Token:\s+stored in the system keychain' 'auth status'
  Assert-Match $r "Org:\s+Yandex 360 ``$OrgId``" 'auth status'

  Write-Step 'serve: MCP initialize and tools/list (read-only profile)'
  $r = Invoke-McpSession
  Assert-NoPanic $r 'serve'
  Assert-NoToken $r 'serve'
  if ($r.Out -notmatch '"id":1,.*"serverInfo"') { [Console]::Error.WriteLine($r.All); throw 'serve did not answer initialize' }
  if ($r.Out -notmatch '"id":2,.*"tools"') { [Console]::Error.WriteLine($r.All); throw 'serve did not answer tools/list' }
  if ($r.Out -notmatch '"name":"get_page"') { throw 'tools/list has no get_page' }
  foreach ($tool in 'api_search', 'api_request') {
    if ($r.Out -notmatch "`"name`":`"$tool`"") { throw "tools/list has no $tool" }
  }
  if ($r.Out -match '"readOnlyHint":false' -or $r.Out -match '"name":"create_page"') { throw 'write tools are registered with a read-only profile' }
  Write-Info "tools/list: $(([regex]::Matches($r.Out, '"name":"[a-z0-9_]+"')).Count) tools"

  Write-Step 'serve with a removed option: only a notice'
  $r = Invoke-McpSession @('--allow-destructive')
  Assert-NoPanic $r 'serve --allow-destructive'
  Assert-NoToken $r 'serve --allow-destructive'
  if ($r.Err -notmatch 'wiki-mcp ui') { [Console]::Error.WriteLine($r.All); throw 'serve did not explain the removed option' }
  if ($r.Out -notmatch '"name":"setup_required"') { [Console]::Error.WriteLine($r.All); throw 'serve with a removed option has no notice for the agent' }
  if ($r.Out -match '"name":"get_page"') { throw 'serve with a removed option has Wiki tools' }

  Write-Step 'Profile access: destructive'
  $profiles = (Get-Content -Raw $ProfilesFile) -replace 'allow_write = false', 'allow_write = true' -replace 'allow_destructive = false', 'allow_destructive = true'
  [IO.File]::WriteAllText($ProfilesFile, $profiles, (New-Object System.Text.UTF8Encoding $false))
  if ((Get-Content -Raw $ProfilesFile) -notmatch 'allow_destructive = true') { throw 'the profile did not get the destructive access' }

  Write-Step 'auth status: access from the profile'
  $r = Invoke-Bin @('auth', 'status', '--skip-check', '--profile', $SmokeProfile)
  Assert-NoPanic $r 'auth status'
  Assert-NoToken $r 'auth status'
  if ($r.Code -ne 0) { [Console]::Error.WriteLine($r.All); throw "auth status: code $($r.Code)" }
  Assert-Match $r 'Access:\s+destructive \(read, write and delete tools' 'auth status'
  Assert-Match $r 'Approval:\s+not used on this platform' 'auth status'

  Write-Step 'serve: write and delete tools from the profile access'
  $r = Invoke-McpSession
  Assert-NoPanic $r 'serve (destructive profile)'
  Assert-NoToken $r 'serve (destructive profile)'
  if ($r.Out -notmatch '"name":"create_page"') { [Console]::Error.WriteLine($r.All); throw 'no create_page with the destructive profile' }
  if ($r.Out -notmatch '"destructiveHint":true') { throw 'no delete tools with the destructive profile' }
  Write-Info "tools/list: $(([regex]::Matches($r.Out, '"name":"[a-z0-9_]+"')).Count) tools"

  Write-Step 'serve: no delete tools with write access'
  $profiles = $profiles -replace 'allow_destructive = true', 'allow_destructive = false'
  [IO.File]::WriteAllText($ProfilesFile, $profiles, (New-Object System.Text.UTF8Encoding $false))
  $r = Invoke-McpSession
  Assert-NoPanic $r 'serve (write profile)'
  Assert-NoToken $r 'serve (write profile)'
  if ($r.Out -notmatch '"name":"create_page"') { [Console]::Error.WriteLine($r.All); throw 'no create_page with the write profile' }
  if ($r.Out -match '"destructiveHint":true') { throw 'delete tools are registered with the write profile' }

  Write-Step 'auth logout --forget'
  $r = Invoke-Bin @('auth', 'logout', '--forget', '--profile', $SmokeProfile)
  Assert-NoPanic $r 'auth logout'
  if ($r.Code -ne 0) { [Console]::Error.WriteLine($r.All); throw "auth logout: code $($r.Code)" }
  Assert-Match $r 'removed from the system keychain' 'auth logout'
  if ([SmokeCred]::Exists($Target)) { throw 'the credential is still in Credential Manager after logout' }
  if ((Test-Path $ProfilesFile) -and ((Get-Content -Raw $ProfilesFile) -match [regex]::Escape("profiles.$SmokeProfile"))) {
    throw 'the profile is still in profiles.toml after logout --forget'
  }

  Write-Step 'Done: the token is stored in, read from and removed in Credential Manager, serve answers over stdio and HTTP'
} finally {
  foreach ($t in $Target, $ProbeTarget) {
    try { [SmokeCred]::Delete($t) } catch { Write-Info "cleanup ${t}: $($_.Exception.Message)" }
  }
  Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue
}
