# LopyMarket installer for Windows.
# Installs Node.js and Git if needed (and PostgreSQL if you keep the data on this PC),
# downloads the app to C:\LopyMarket, and registers
# the worker and the dashboard to start automatically every time the PC boots
# (before anyone logs in). Run it again any time to update.
#
# Run in PowerShell *as Administrator*:
#   irm https://raw.githubusercontent.com/cosmin483/LopyMarket/main/scripts/install-windows.ps1 | iex

$ErrorActionPreference = 'Stop'
$Repo = 'https://github.com/cosmin483/LopyMarket.git'
$Dir = 'C:\LopyMarket'
$Port = 3000

function Step($msg) { Write-Host "`n==> $msg" -ForegroundColor Yellow }
function Refresh-Path {
  $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
}

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) {
  Write-Host 'Please run PowerShell as Administrator (right-click PowerShell > Run as administrator) and try again.' -ForegroundColor Red
  return
}

# ---- 1. Node.js and Git ------------------------------------------------------
Step 'Checking Node.js and Git'
Refresh-Path
$nodeOk = $false
if (Get-Command node -ErrorAction SilentlyContinue) {
  $major = [int]((node -v).TrimStart('v').Split('.')[0])
  $nodeOk = $major -ge 20
}
if (-not $nodeOk) {
  Write-Host 'Installing Node.js LTS...'
  winget install --id OpenJS.NodeJS.LTS -e --scope machine --accept-source-agreements --accept-package-agreements --silent
}
if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
  Write-Host 'Installing Git...'
  winget install --id Git.Git -e --scope machine --accept-source-agreements --accept-package-agreements --silent
}
Refresh-Path
$node = (Get-Command node).Source
Write-Host "Node $(node -v) at $node"

# ---- 2. Download or update the app -------------------------------------------
Step "Getting the app into $Dir"
if (Test-Path "$Dir\.git") {
  git -C $Dir pull --ff-only
} else {
  git clone $Repo $Dir
}
Set-Location $Dir

# ---- 3. Settings and database ----------------------------------------------------
$envFile = "$Dir\.env"
$envVars = [ordered]@{}
if (Test-Path $envFile) {
  foreach ($line in Get-Content $envFile) {
    if ($line -match '^\s*([A-Z_]+)=(.*)$') { $envVars[$matches[1]] = $matches[2] }
  }
}

$useLocal = $false
if (-not $envVars.Contains('DATABASE_URL')) {
  Step 'Where to keep the data'
  Write-Host '  1) On this PC (recommended: free, no limits)'
  Write-Host '  2) Neon (online)'
  $useLocal = (Read-Host 'Choose 1 or 2') -ne '2'
  if (-not $useLocal) {
    $db = (Read-Host 'Paste your Neon connection string (postgresql://...)').Trim()
    if (-not $db.StartsWith('postgres')) { throw 'That does not look like a Postgres connection string.' }
    $envVars['DATABASE_URL'] = $db
  }
} elseif ($envVars['DATABASE_URL'] -match 'neon\.tech') {
  Step 'Database'
  Write-Host 'Your settings point to Neon. If Neon says the quota is exceeded, switch to a database on this PC.'
  $useLocal = (Read-Host 'Switch to a database on this PC? (y/n)') -match '^[yY]'
}

if ($useLocal) {
  Step 'Setting up the database on this PC'
  $pgBin = 'C:\Program Files\PostgreSQL\17\bin'
  $service = Get-Service -Name 'postgresql-x64-17' -ErrorAction SilentlyContinue
  if (-not $service) {
    # Random password for the database's admin account; only this app needs it.
    $chars = [char[]]'abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789'
    $pgPass = -join (1..24 | ForEach-Object { $chars | Get-Random })
    Write-Host 'Installing PostgreSQL 17 (a few minutes)...'
    winget install --id PostgreSQL.PostgreSQL.17 -e --scope machine --accept-source-agreements --accept-package-agreements --silent `
      --override "--mode unattended --unattendedmodeui none --superpassword $pgPass --serverport 5432 --enable-components server,commandlinetools"
    $service = Get-Service -Name 'postgresql-x64-17' -ErrorAction SilentlyContinue
    if (-not $service) { throw 'PostgreSQL did not install. Scroll up for the installer error.' }
    Set-Content -Path "$Dir\.pgpass.txt" -Value "PostgreSQL admin user: postgres`r`nPassword: $pgPass" -Encoding ascii
    icacls "$Dir\.pgpass.txt" /inheritance:r /grant:r 'Administrators:F' 'SYSTEM:F' | Out-Null
  } else {
    if (-not (Test-Path "$Dir\.pgpass.txt")) {
      throw "PostgreSQL is already installed on this PC but I don't know its password. Put 'Password: <your postgres password>' in $Dir\.pgpass.txt and run this again."
    }
    $pgPass = ((Get-Content "$Dir\.pgpass.txt") -match '^Password: ' -replace '^Password: ', '').Trim()
  }
  Set-Service -Name $service.Name -StartupType Automatic
  if ($service.Status -ne 'Running') { Start-Service -Name $service.Name }
  $env:PGPASSWORD = $pgPass
  $exists = & "$pgBin\psql.exe" -h localhost -U postgres -tAc "SELECT 1 FROM pg_database WHERE datname='lopymarket'"
  if ($exists -ne '1') { & "$pgBin\psql.exe" -h localhost -U postgres -c 'CREATE DATABASE lopymarket' | Out-Null }
  Remove-Item Env:PGPASSWORD
  $envVars['DATABASE_URL'] = "postgresql://postgres:$pgPass@localhost:5432/lopymarket"
  Write-Host 'Database ready (it starts automatically with Windows).'
}

if (-not $envVars.Contains('DASHBOARD_PASSWORD')) {
  $pw = (Read-Host 'Dashboard password (leave empty for none)').Trim()
  if ($pw) { $envVars['DASHBOARD_PASSWORD'] = $pw }
}
if (Test-Path $envFile) { icacls $envFile /reset | Out-Null }
Set-Content -Path $envFile -Value ($envVars.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -Encoding ascii
# Only Administrators and the system account may read the settings file.
icacls $envFile /inheritance:r /grant:r 'Administrators:F' 'SYSTEM:F' | Out-Null

# ---- 4. Install and build -------------------------------------------------------
Step 'Installing packages and building the dashboard (a few minutes the first time)'
# On updates: stop the running copy first, or Windows keeps its files locked.
Stop-ScheduledTask -TaskName 'LopyMarket Worker' -ErrorAction SilentlyContinue
Stop-ScheduledTask -TaskName 'LopyMarket Dashboard' -ErrorAction SilentlyContinue
Get-CimInstance Win32_Process -Filter "Name='node.exe'" |
  Where-Object { $_.CommandLine -like '*LopyMarket*' } |
  ForEach-Object { Invoke-CimMethod -InputObject $_ -MethodName Terminate | Out-Null }
npm ci --no-audit --no-fund
if ($LASTEXITCODE -ne 0) { throw 'npm ci failed' }
$env:NEXT_TELEMETRY_DISABLED = '1'
npm run build
if ($LASTEXITCODE -ne 0) { throw 'Dashboard build failed' }

# ---- 5. Launchers that restart the app if it ever stops -------------------------
New-Item -ItemType Directory -Force -Path "$Dir\logs" | Out-Null
$workerCmd = @"
@echo off
cd /d $Dir
:loop
for %%F in (logs\worker.log) do if %%~zF GTR 52428800 move /y logs\worker.log logs\worker.old.log >nul
echo [%date% %time%] starting worker>> logs\worker.log
"$node" --env-file=.env "$Dir\src\worker\index.js" >> logs\worker.log 2>&1
echo [%date% %time%] worker stopped, restarting in 10s>> logs\worker.log
timeout /t 10 /nobreak >nul
goto loop
"@
$dashCmd = @"
@echo off
cd /d $Dir
set NEXT_TELEMETRY_DISABLED=1
:loop
for %%F in (logs\dashboard.log) do if %%~zF GTR 52428800 move /y logs\dashboard.log logs\dashboard.old.log >nul
"$node" "$Dir\node_modules\next\dist\bin\next" start -p $Port >> logs\dashboard.log 2>&1
timeout /t 10 /nobreak >nul
goto loop
"@
Set-Content -Path "$Dir\run-worker.cmd" -Value $workerCmd -Encoding ascii
Set-Content -Path "$Dir\run-dashboard.cmd" -Value $dashCmd -Encoding ascii

# ---- 6. Start on boot -------------------------------------------------------------
Step 'Registering start-on-boot tasks'
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
  -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$trigger = New-ScheduledTaskTrigger -AtStartup
foreach ($t in @(@{ Name = 'LopyMarket Worker'; Cmd = 'run-worker.cmd' }, @{ Name = 'LopyMarket Dashboard'; Cmd = 'run-dashboard.cmd' })) {
  $action = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument "/c `"$Dir\$($t.Cmd)`"" -WorkingDirectory $Dir
  Register-ScheduledTask -TaskName $t.Name -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
  Start-ScheduledTask -TaskName $t.Name
}

# Let phones and laptops on your home network open the dashboard.
if (-not (Get-NetFirewallRule -DisplayName 'LopyMarket Dashboard' -ErrorAction SilentlyContinue)) {
  New-NetFirewallRule -DisplayName 'LopyMarket Dashboard' -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow -Profile Private | Out-Null
}

# ---- 7. Sleep ------------------------------------------------------------------------
Step 'Sleep'
Write-Host 'The worker can only record trades while the PC is awake.'
$answer = Read-Host 'Stop this PC from going to sleep while plugged in? (y/n)'
if ($answer -match '^[yY]') {
  powercfg /change standby-timeout-ac 0
  powercfg /change hibernate-timeout-ac 0
  Write-Host 'Sleep turned off while plugged in. The screen can still turn off.'
}

# ---- 8. Check it's running ------------------------------------------------------------
Step 'Checking'
Start-Sleep -Seconds 15
$ip = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.PrefixOrigin -eq 'Dhcp' } | Select-Object -First 1).IPAddress
Write-Host "`nLast worker log lines:" -ForegroundColor Yellow
Get-Content "$Dir\logs\worker.log" -Tail 8 -ErrorAction SilentlyContinue
Write-Host "`nDone." -ForegroundColor Green
Write-Host "  Dashboard on this PC:      http://localhost:$Port"
if ($ip) { Write-Host "  From your phone (home wifi): http://${ip}:$Port" }
Write-Host "  Logs:                       $Dir\logs"
Write-Host '  Update later:               run the same install command again'
