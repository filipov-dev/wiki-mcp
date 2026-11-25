# Релизная сборка wiki-mcp.exe (x86_64-pc-windows-msvc) на self-hosted
# Windows-раннере.
#
#   powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File scripts/ci/windows-build.ps1 [-Check] [-BudgetSeconds N [-Final]]
#
# Без флагов — релизная сборка (задача release-windows-x86_64 релиза).
# -Check (кубы test-* задачи windows-check в PR и main): вместо релизной сборки
# cargo test и cargo clippy -D warnings для x86_64-pc-windows-msvc в профиле dev.
# Только так компилируется и проверяется код под cfg(windows): Linux- и
# macOS-сборки его не видят. Профиль dev: без оптимизаций сборка с нуля короче,
# а отладочная информация тестам не нужна (PDB у MSVC линкуются долго).
#
# Лимиты SourceCraft CI: куб — до 1200 с, задача — до 3600 с, в том числе на
# self-hosted раннере. Сборка с нуля (aws-lc-sys, сгенерированный клиент API)
# дольше одного куба, поэтому:
#   - каталог сборки cargo — в профиле пользователя раннера
#     (%LOCALAPPDATA%\wiki-mcp-ci\target, или CARGO_TARGET_DIR).
#     Он переживает кубы одной задачи, но не задачи: каждая задача на
#     Windows-раннере получает чистую ОС, rustup ставится заново, а сборка
#     идёт с нуля;
#   - -BudgetSeconds N: если cargo не успел за N секунд от старта скрипта,
#     дерево процессов cargo завершается, а скрипт выходит с кодом 0 —
#     следующий куб с тем же вызовом продолжает с готовых артефактов.
#     С -Final нехватка времени — ошибка (последний куб цепочки);
#   - после успеха в рабочем каталоге задачи остаётся отметка
#     target\windows-build-<release|check>.done, и следующие кубы цепочки
#     сразу выходят.
#
# Скрипт совместим с Windows PowerShell 5.1 и PowerShell 7. Файл сохранён
# в UTF-8 с BOM: без BOM Windows PowerShell 5.1 читает его в кодировке ANSI.
# Сообщения в лог — на английском: кодировка консоли раннера заранее неизвестна.
#
# Шаги:
#   1. Окружение раннера в лог: Windows, PowerShell, git, bash, MSVC.
#   2. rustup: из PATH или %USERPROFILE%\.cargo\bin; если его нет — ставится
#      в профиль пользователя раннера (rustup-init.exe с static.rust-lang.org),
#      без прав администратора. Тулчейн — из rust-toolchain.toml.
#   3. MSVC (Visual Studio Build Tools с компонентом VC.Tools.x86.x64) нужен
#      для линковки и C-кода aws-lc-sys. Скрипт его не ставит: без MSVC —
#      понятная ошибка.
#   4. cargo build --release --locked --target x86_64-pc-windows-msvc.
#      CRT линкуется статически (+crt-static): бинарнику не нужен
#      Visual C++ Redistributable (vcruntime140.dll) на машине пользователя.
#
# Результат: target\x86_64-pc-windows-msvc\release\wiki-mcp.exe в
# рабочем каталоге (копия из каталога сборки).
[CmdletBinding()]
param([switch]$Check, [int]$BudgetSeconds = 0, [switch]$Final)

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$Started = Get-Date
$Target = 'x86_64-pc-windows-msvc'
$BinName = 'wiki-mcp'
$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Set-Location $Root

function Write-Step([string]$Message) { [Console]::Error.WriteLine("==> $Message") }
function Write-Info([string]$Message) { [Console]::Error.WriteLine("    $Message") }

$Mode = if ($Check) { 'check' } else { 'release' }
$DoneMarker = Join-Path $Root "target\windows-build-$Mode.done"
if (Test-Path $DoneMarker) {
  Write-Step "windows-build ($Mode) already finished in an earlier cube of this task"
  exit 0
}

# Внешняя команда с проверкой кода выхода. stderr внешней команды в Windows
# PowerShell 5.1 при перенаправлении превращается в ErrorRecord, а с
# ErrorActionPreference=Stop — в исключение (cargo пишет прогресс в stderr).
# Поэтому на время вызова Continue, а строки печатаются как есть.
function Invoke-Native {
  param([Parameter(Mandatory = $true)][string]$FilePath, [string[]]$ArgumentList = @())
  $saved = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    & $FilePath @ArgumentList 2>&1 | ForEach-Object {
      if ($_ -is [System.Management.Automation.ErrorRecord]) {
        [Console]::Error.WriteLine($_.Exception.Message)
      } else {
        [Console]::Out.WriteLine([string]$_)
      }
    }
    $code = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $saved
  }
  if ($code -ne 0) { throw "$FilePath $($ArgumentList -join ' ') exited with code $code" }
}

# Строка версии инструмента для лога; отсутствие инструмента — не ошибка.
function Get-ToolVersion([string]$Name, [string[]]$VersionArgs = @('--version')) {
  $cmd = Get-Command $Name -ErrorAction SilentlyContinue
  if (-not $cmd) { return 'not found' }
  $saved = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $out = & $cmd.Source @VersionArgs 2>&1 | Select-Object -First 1
  } catch {
    $out = $_.Exception.Message
  } finally {
    $ErrorActionPreference = $saved
  }
  return "$($cmd.Source): $out"
}

# --- Окружение ---------------------------------------------------------------
Write-Step 'Runner environment'
$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
if ($os) { Write-Info "Windows: $($os.Caption) $($os.Version) ($($os.OSArchitecture))" }
Write-Info "PowerShell: $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"
Write-Info "User: $([Environment]::UserDomainName)\$([Environment]::UserName); profile: $env:USERPROFILE"
Write-Info "Interactive: $([Environment]::UserInteractive); working directory: $Root"
foreach ($tool in 'git', 'curl.exe', 'tar.exe', 'nasm', 'cmake', 'cargo', 'rustup') {
  Write-Info "$tool -> $(Get-ToolVersion $tool)"
}
# bash не запускается: C:\Windows\System32\bash.exe — это WSL, и без
# установленного дистрибутива он может ждать ввода.
$bashCmd = @(Get-Command bash -All -ErrorAction SilentlyContinue)
Write-Info "bash -> $(if ($bashCmd.Count -gt 0) { ($bashCmd | ForEach-Object { $_.Source }) -join '; ' } else { 'not found' })"

$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$vcTools = $null
if (Test-Path $vswhere) {
  $vcTools = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
    -property installationPath 2>$null | Select-Object -First 1
  $vsAll = & $vswhere -all -products '*' -format value -property displayName 2>$null
  Write-Info "Visual Studio: $(@($vsAll) -join '; ')"
} else {
  Write-Info "vswhere not found: $vswhere"
}
if (-not $vcTools) {
  # Окружение Developer Command Prompt: cl.exe уже в PATH.
  $cl = Get-Command cl.exe -ErrorAction SilentlyContinue
  if ($cl) { $vcTools = $cl.Source }
}
Write-Info "MSVC C++ build tools: $(if ($vcTools) { $vcTools } else { 'not found' })"

# Без MSVC скрипт останавливается до установки rustup: rustup-init без MSVC
# предлагает поставить Visual Studio, а системное ПО на раннер ставит владелец.
if (-not $vcTools) {
  throw ('MSVC C++ build tools were not found. Install Visual Studio Build Tools with the ' +
    '"Desktop development with C++" workload (component Microsoft.VisualStudio.Component.VC.Tools.x86.x64) on the runner.')
}

# --- rustup ------------------------------------------------------------------
$cargoHome = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path $env:USERPROFILE '.cargo' }
$cargoBin = Join-Path $cargoHome 'bin'
# Бинарники rustup — первыми в PATH, как в macos-build.sh.
$env:PATH = "$cargoBin;$env:PATH"
if (-not (Get-Command rustup -ErrorAction SilentlyContinue)) {
  Write-Step "rustup not found, installing it for user $([Environment]::UserName)"
  $installer = Join-Path ([IO.Path]::GetTempPath()) "rustup-init-$PID.exe"
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  Invoke-WebRequest -UseBasicParsing -Uri "https://static.rust-lang.org/rustup/dist/$Target/rustup-init.exe" -OutFile $installer
  try {
    Invoke-Native $installer @('-y', '--no-modify-path', '--profile', 'minimal', '--default-toolchain', 'none')
  } finally {
    Remove-Item -Force $installer -ErrorAction SilentlyContinue
  }
}

Write-Step 'Toolchain from rust-toolchain.toml'
Invoke-Native rustup @('--version')
# `rustup toolchain install` без имени тулчейна читает rust-toolchain.toml
# начиная с rustup 1.28; старый rustup ставит тулчейн при `rustup show`.
try {
  Invoke-Native rustup @('toolchain', 'install', '--profile', 'minimal')
} catch {
  Write-Info "rustup toolchain install failed ($($_.Exception.Message)), trying rustup show"
  Invoke-Native rustup @('show')
}
Invoke-Native rustup @('target', 'add', $Target)
Invoke-Native rustc @('-vV')
Invoke-Native cargo @('--version')

# --- Сборка ------------------------------------------------------------------
# RUSTFLAGS при явном --target применяются только к целевым артефактам, не к
# build.rs и proc-macro: статический CRT не мешает сборочным скриптам.
$env:RUSTFLAGS = '-C target-feature=+crt-static'
$env:CARGO_PROFILE_RELEASE_STRIP = 'symbols'
if (-not $env:CARGO_TERM_COLOR) { $env:CARGO_TERM_COLOR = 'never' }
# aws-lc-sys собирает ассемблер x86_64 через NASM; без NASM на раннере берутся
# готовые объектные файлы из самого крейта.
if (-not (Get-Command nasm -ErrorAction SilentlyContinue)) {
  $env:AWS_LC_SYS_PREBUILT_NASM = '1'
  Write-Info 'NASM not found: AWS_LC_SYS_PREBUILT_NASM=1'
}
# Узлы MSBuild (если C-код собирается через CMake) не остаются жить после сборки.
$env:MSBUILDDISABLENODEREUSE = '1'

# Каталог сборки: см. лимиты в начале файла. cargo блокирует каталог на время
# сборки, поэтому параллельные запуски не портят друг другу артефакты, а ждут.
if (-not $env:CARGO_TARGET_DIR) {
  $env:CARGO_TARGET_DIR = Join-Path $env:LOCALAPPDATA 'wiki-mcp-ci\target'
}
Write-Info "CARGO_TARGET_DIR: $env:CARGO_TARGET_DIR"

# Процессы сборки, которые могут пережить cargo: mspdbsrv.exe (сервер PDB у
# cl.exe и link.exe) и узлы MSBuild отделяются от дерева процессов, taskkill /T
# их не находит, а унаследованные дескрипторы консоли куба они держат — и раннер
# ждёт их до лимита куба. Завершаются только процессы, которых не было до
# запуска cargo, и программы из каталога сборки (build-скрипты, тесты).
$LeftoverNames = @('mspdbsrv', 'MSBuild', 'cl', 'link', 'cmake', 'nasm', 'rustc', 'cargo')
function Get-LeftoverIds {
  @(Get-Process -Name $LeftoverNames -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
}
function Stop-Leftovers([int[]]$Before) {
  $targetDir = $env:CARGO_TARGET_DIR.TrimEnd('\') + '\'
  $named = @(Get-Process -Name $LeftoverNames -ErrorAction SilentlyContinue |
      Where-Object { $Before -notcontains $_.Id })
  $built = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
      $path = $null
      try { $path = $_.Path } catch { }
      $path -and $path.StartsWith($targetDir, [StringComparison]::OrdinalIgnoreCase)
    })
  foreach ($p in ($named + $built)) {
    Write-Info "Stopping leftover $($p.ProcessName) (pid $($p.Id))"
    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
  }
}

# cargo с ограничением по времени. Вывод не перехватывается: дочерний процесс
# пишет прямо в консоль куба. Возвращает $false, если время вышло и дерево
# процессов (cargo, rustc, cl.exe, cmake) завершено.
function Invoke-Cargo([string[]]$CargoArgs) {
  Write-Step "cargo $($CargoArgs -join ' ')"
  if ($BudgetSeconds -le 0) {
    Invoke-Native cargo $CargoArgs
    return $true
  }
  $left = [int]($BudgetSeconds - ((Get-Date) - $Started).TotalSeconds)
  if ($left -le 0) { return $false }
  $before = Get-LeftoverIds
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = (Get-Command cargo).Source
  $psi.Arguments = $CargoArgs -join ' '
  $psi.WorkingDirectory = $Root
  $psi.UseShellExecute = $false
  $proc = [System.Diagnostics.Process]::Start($psi)
  if (-not $proc.WaitForExit($left * 1000)) {
    Write-Step "Time budget of $BudgetSeconds s is spent, stopping cargo (pid $($proc.Id))"
    # taskkill пишет в stderr про процессы, которые уже завершились; при 'Stop'
    # Windows PowerShell 5.1 превратил бы это в исключение и уронил куб.
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      & taskkill.exe /T /F /PID $proc.Id 2>&1 | ForEach-Object {
        if ($_ -is [System.Management.Automation.ErrorRecord]) { Write-Info $_.Exception.Message } else { Write-Info ([string]$_) }
      }
    } finally {
      $ErrorActionPreference = $saved
    }
    $null = $proc.WaitForExit(30000)
    Stop-Leftovers $before
    return $false
  }
  $proc.WaitForExit()
  Stop-Leftovers $before
  if ($proc.ExitCode -ne 0) { throw "cargo $($CargoArgs -join ' ') exited with code $($proc.ExitCode)" }
  return $true
}

function Stop-OnBudget {
  $spent = [int]((Get-Date) - $Started).TotalSeconds
  if ($Final) {
    throw ("The build did not finish within the time budget ($spent s) of the last cube. " +
      'Every task on the runner starts on a clean OS, so a rerun starts from scratch: ' +
      'add a cube to the chain in .sourcecraft/ci.yaml.')
  }
  Write-Step "Not finished after $spent s; the next cube continues from $env:CARGO_TARGET_DIR"
  exit 0
}

if ($Check) {
  # Код под cfg(windows) проверяется только здесь: Linux- и macOS-сборки его не компилируют.
  # Профиль dev без отладочной информации (см. начало файла). Сначала тесты:
  # clippy после них переиспользует build-скрипты и proc-macro.
  $env:CARGO_PROFILE_DEV_DEBUG = '0'
  if (-not (Invoke-Cargo @('test', '--locked', '--no-fail-fast', '--target', $Target))) { Stop-OnBudget }
  if (-not (Invoke-Cargo @('clippy', '--all-targets', '--locked', '--target', $Target, '--', '-D', 'warnings'))) { Stop-OnBudget }
} else {
  if (-not (Invoke-Cargo @('build', '--release', '--locked', '--target', $Target, '-p', $BinName))) { Stop-OnBudget }

  $built = Join-Path $env:CARGO_TARGET_DIR "$Target\release\$BinName.exe"
  if (-not (Test-Path $built)) { throw "binary not found: $built" }
  # Следующие кубы берут бинарник из рабочего каталога задачи.
  $binary = Join-Path $Root "target\$Target\release\$BinName.exe"
  $null = New-Item -ItemType Directory -Force -Path (Split-Path $binary)
  Copy-Item -Force $built $binary

  # Имена импортируемых DLL лежат в PE как ASCII-строки: vcruntime140.dll в них
  # означает динамический CRT, которому нужен Visual C++ Redistributable.
  $bytes = [IO.File]::ReadAllBytes($binary)
  $text = [Text.Encoding]::ASCII.GetString($bytes)
  if ($text.IndexOf('vcruntime140', [StringComparison]::OrdinalIgnoreCase) -ge 0) {
    throw "$binary imports vcruntime140.dll: the C runtime is not linked statically"
  }
  Write-Step "Built $binary ($([math]::Round($bytes.Length / 1MB, 1)) MB, static CRT)"
}

$null = New-Item -ItemType Directory -Force -Path (Split-Path $DoneMarker)
Set-Content -Path $DoneMarker -Value (Get-Date -Format o) -Encoding ASCII
Write-Step "windows-build ($Mode) finished in $([int]((Get-Date) - $Started).TotalSeconds) s"
