#Requires -Version 7
# Joins this machine to testor as an agent: a laptop, a server, a VM, the machine testor runs on.
# testor serves this script (http://<testor>:6767/agent-install.ps1) and prints the command that
# runs it with a one-time join code (`task testor:join`, the dashboard, POST /api/v1/agents/codes):
#
#   pwsh agent-install.ps1 -Server http://main:6767 -Code <join code> [-Name box-agent]
#        [-Labels gpu,linux] [-Standby] [-AgentHome ~/testor-agent] [-NoService]
#   pwsh agent-install.ps1 -Uninstall [-AgentHome ~/testor-agent] [-Purge]
#
# It:
#   1. trades the code for an agent user of its own (-Name, by default <host>-agent) and its
#      token, kept in <home>/agent.token (mode 0600; the agent renews it before it expires);
#   2. downloads run.ps1, agent.ps1 and device.ps1 (and on Windows sysinfo.ps1) from testor,
#      checking each against the SHA-256 testor lists;
#   3. writes <home>/agent.json: testor's address, the labels (this OS and architecture, and
#      -Labels), -Standby, "upload": true; the projects of an agent.json already there are kept
#      (an agent runs only the commands its own agent.json lists: add them, docs/jobs.md);
#   4. installs a service that starts the agent at boot and keeps it running, through
#      <home>/agent-start.ps1, which puts the usual tool folders on the PATH first (fnm's
#      default Node, Homebrew, ~/.local/bin, mise and asdf shims; on Windows the registry PATH):
#        Windows  the scheduled task "Testor Agent" (S4U at startup as an administrator,
#                 otherwise at this user's logon)
#        Linux    the systemd user unit testor-agent.service (lingering on when allowed)
#        macOS    the launchd agent dev.testor.agent (runs while the user is logged in)
#      -NoService skips it (a container, or a supervisor of your own): start agent-start.ps1.
#
# Running it again with a new code updates the scripts and the token and keeps agent.json's
# projects. The machine only connects out to testor: no inbound port.
[CmdletBinding()]
param(
  [string]$Server,
  [string]$Code,
  [string]$Name,
  [string[]]$Labels = @(),
  [switch]$Standby,
  [string]$AgentHome = (Join-Path $HOME "testor-agent"),
  [switch]$NoService,
  [switch]$Uninstall,
  [switch]$Purge
)
$ErrorActionPreference = "Stop"
$taskName = "Testor Agent"
$label = "dev.testor.agent"
$unit = Join-Path $HOME ".config/systemd/user/testor-agent.service"
$plist = Join-Path $HOME "Library/LaunchAgents/$label.plist"
$AgentHome = [IO.Path]::GetFullPath($AgentHome)

function Remove-Service {
  if ($IsWindows) {
    if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false }
  } elseif ($IsMacOS) {
    if (Test-Path $plist) {
      launchctl bootout "gui/$(id -u)/$label" 2>$null
      # bootout returns before the job is gone; a bootstrap before then fails (error 5).
      for ($i = 0; $i -lt 40; $i++) { launchctl print "gui/$(id -u)/$label" *> $null; if ($LASTEXITCODE) { break }; Start-Sleep -Milliseconds 250 }
      Remove-Item $plist
    }
  } elseif (Test-Path $unit) {
    systemctl --user disable --now testor-agent.service 2>$null; Remove-Item $unit; systemctl --user daemon-reload
  }
}

if ($Uninstall) {
  Remove-Service
  if ($Purge -and (Test-Path $AgentHome)) { Remove-Item -Recurse -Force $AgentHome; "removed $AgentHome" }
  "the agent's service is removed$(if (-not $Purge) { "; $AgentHome is kept (-Purge deletes it)" })"
  return
}
if (-not $Server -or -not $Code) { throw "give -Server (testor's address) and -Code (a join code from testor)" }
$Server = $Server.TrimEnd("/")

$hostName = [Net.Dns]::GetHostName().ToLower() -replace "\..*$", ""
if (-not $Name) { $Name = "$hostName-agent" -replace "[^a-z0-9_.@-]", "-" }
$null = New-Item -ItemType Directory -Force $AgentHome

# 1. The agent user and its token.
try {
  $joined = Invoke-RestMethod -Method Post -Uri "$Server/api/v1/enroll" -ContentType "application/json" `
    -Body (@{ code = $Code; name = $Name } | ConvertTo-Json -Compress)
} catch {
  $why = try { ($_.ErrorDetails.Message | ConvertFrom-Json).error.message } catch { $_.Exception.Message }
  throw "testor did not take the code: $why"
}
$tokenFile = Join-Path $AgentHome "agent.token"
Set-Content -NoNewline -LiteralPath $tokenFile -Value $joined.token
if (-not $IsWindows) { chmod 600 $tokenFile }
"joined $Server as $($joined.agent)"
$auth = @{ Authorization = "Bearer $($joined.token)" }

# 2. The scripts, checked against testor's list.
$manifest = Invoke-RestMethod -Uri "$Server/api/v1/agent/scripts" -Headers $auth
$wanted = @("run.ps1", "agent.ps1", "device.ps1") + @(if ($IsWindows) { "sysinfo.ps1" })
foreach ($script in $wanted) {
  $entry = $manifest.$script
  if (-not $entry) { throw "testor does not serve $script" }
  $target = Join-Path $AgentHome $script
  $part = "$target.part"
  Invoke-WebRequest -Uri "$Server/api/v1/agent/scripts/$script" -Headers $auth -OutFile $part
  $sha = (Get-FileHash -LiteralPath $part -Algorithm SHA256).Hash.ToLower()
  if ($sha -ne $entry.sha256) { Remove-Item $part; throw "$script does not match the SHA-256 testor lists" }
  Move-Item -Force $part $target
}
"scripts: $($wanted -join ', ')"

# 3. agent.json: what is there stays, but where testor is and who this machine is.
$configFile = Join-Path $AgentHome "agent.json"
$config = if (Test-Path $configFile) { Get-Content -Raw $configFile | ConvertFrom-Json -AsHashtable } else { [ordered]@{} }
$os = if ($IsWindows) { "windows" } elseif ($IsMacOS) { "macos" } else { "linux" }
$arch = switch ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture) { "Arm64" { "arm64" } "X64" { "x64" } default { "$_".ToLower() } }
$config.server = $Server
$config.tokenFile = "agent.token"
$config.home = $AgentHome
$config.upload = $true
$config.labels = @(@($os, $arch) + $Labels + @($config.labels | Where-Object { $_ }) | Select-Object -Unique)
if ($Standby) { $config.standby = $true }
if (-not $config.projects) { $config.projects = [ordered]@{} }
$config | ConvertTo-Json -Depth 20 | Set-Content -Encoding utf8NoBOM -LiteralPath $configFile
"agent.json: labels $($config.labels -join ', ')$(if ($config.standby) { '; standby' }); projects: $(@($config.projects.Keys) -join ', ')"
if (-not @($config.projects.Keys).Count) {
  Write-Warning "agent.json lists no projects yet: the agent takes no job until it does (docs/jobs.md)."
}

# 4. The start script and the service.
$start = Join-Path $AgentHome "agent-start.ps1"
@'
# Starts testor's agent (agent-install.ps1 wrote it) with the usual tool folders on the PATH, and
# starts it again if it ever ends.
$sep = [IO.Path]::PathSeparator
$dirs = if ($IsWindows) {
  @((Join-Path $HOME "AppData\Roaming\fnm\aliases\default"), "C:\Program Files\Erlang OTP\bin", "C:\Program Files\Elixir\bin") +
  @([Environment]::GetEnvironmentVariable("Path", "Machine") -split ";") + @([Environment]::GetEnvironmentVariable("Path", "User") -split ";")
} else {
  @((Join-Path $HOME ".local/share/fnm/aliases/default/bin"), (Join-Path $HOME "Library/Application Support/fnm/aliases/default/bin"),
    "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", (Join-Path $HOME ".local/bin"),
    (Join-Path $HOME ".local/share/mise/shims"), (Join-Path $HOME ".asdf/shims"), (Join-Path $HOME ".cargo/bin"), (Join-Path $HOME "go/bin"))
}
$env:PATH = (@($dirs | Where-Object { $_ -and (Test-Path -LiteralPath $_) }) + @($env:PATH -split $sep) | Select-Object -Unique) -join $sep
Set-Location $PSScriptRoot
$log = Join-Path $PSScriptRoot "logs/agent.log"
$null = New-Item -ItemType Directory -Force (Split-Path $log)
while ($true) {
  & (Join-Path $PSScriptRoot "agent.ps1") -Config (Join-Path $PSScriptRoot "agent.json") *>> $log
  Start-Sleep -Seconds 5
}
'@ | Set-Content -Encoding utf8NoBOM -LiteralPath $start

if ($NoService) {
  "no service: start it with  pwsh -NoProfile -File $start"
  return
}
$pwsh = (Get-Process -Id $PID).Path
Remove-Service
if ($IsWindows) {
  $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  $action = New-ScheduledTaskAction -Execute $pwsh -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$start`"" -WorkingDirectory $AgentHome
  $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
  $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
  # S4U at startup needs an administrator; otherwise it starts when this user logs on.
  $trigger = if ($admin) { New-ScheduledTaskTrigger -AtStartup } else { New-ScheduledTaskTrigger -AtLogOn -User $user }
  $principal = if ($admin) { New-ScheduledTaskPrincipal -UserId $user -LogonType S4U -RunLevel Limited } else { New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited }
  $null = Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings
  Start-ScheduledTask -TaskName $taskName
  "service: scheduled task `"$taskName`" ($(if ($admin) { 'at startup' } else { 'at logon' }))"
} elseif ($IsMacOS) {
  $null = New-Item -ItemType Directory -Force (Split-Path $plist)
  @"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>$pwsh</string><string>-NoProfile</string><string>-NonInteractive</string><string>-File</string><string>$start</string></array>
  <key>WorkingDirectory</key><string>$AgentHome</string>
  <key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
  <key>StandardErrorPath</key><string>$AgentHome/logs/launchd.log</string>
</dict></plist>
"@ | Set-Content -Encoding utf8NoBOM -LiteralPath $plist
  for ($try = 1; $true; $try++) {
    launchctl bootstrap "gui/$(id -u)" $plist
    if (-not $LASTEXITCODE) { break }
    if ($try -ge 5) { throw "launchd did not load $plist (launchctl bootstrap gui/$(id -u) $plist)" }
    Start-Sleep -Seconds 2
  }
  "service: launchd agent $label (while $env:USER is logged in)"
} else {
  $null = New-Item -ItemType Directory -Force (Split-Path $unit)
  @"
[Unit]
Description=testor agent
After=network-online.target

[Service]
ExecStart=$pwsh -NoProfile -NonInteractive -File $start
WorkingDirectory=$AgentHome
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
"@ | Set-Content -Encoding utf8NoBOM -LiteralPath $unit
  systemctl --user daemon-reload
  systemctl --user enable --now testor-agent.service
  if ($LASTEXITCODE) { throw "systemd did not start testor-agent.service (systemctl --user status testor-agent)" }
  # Without lingering, user services stop at logout and do not start at boot.
  loginctl enable-linger $env:USER 2>$null
  "service: systemd user unit testor-agent.service"
}
"log: $(Join-Path $AgentHome 'logs/agent.log')"
