#Requires -Version 7
# testor's device reporter: the stats of the machine an agent runs on (OS, machine, CPU, memory,
# GPU, disks, network, battery, processes), sent to testor so its dashboard shows this machine as
# a node beside its own. agent.ps1 starts it on a machine other than testor's ("upload": true;
# "device": false turns it off) and it ends with the agent. Windows, Linux, macOS.
#
#   pwsh device.ps1 -Config agent.json -Parent <agent's pid>   # reports until the agent ends
#   pwsh device.ps1 -Config agent.json -Once                   # one report (static and a sample)
#
# The shape is the one testor keeps for its own machine (docs/api.md, "Device"): Windows reads
# it with sysinfo.ps1 (testor's own sampler, beside this file), Linux from /proc and /sys, macOS
# from sysctl, vm_stat, ps, netstat, iostat, df and pmset. testor's answer says how to sample
# next: full every 3 s while someone watches its dashboard, light every 15 s otherwise.
#
# The jobs running here (agent.ps1 writes <home>/active/<job id>, holding the run's pid) are
# reported under "jobs": each one's process tree's CPU, memory and top processes.
param(
  [string]$Config = (Join-Path $PSScriptRoot "agent.json"),
  [int]$Parent = 0,
  [switch]$Once
)
$ErrorActionPreference = "Stop"

function Expand([string]$path) { if ($path -like "~*") { Join-Path $HOME $path.Substring(1).TrimStart("/", "\") } else { $path } }
$settings = Get-Content -Raw -LiteralPath $Config | ConvertFrom-Json -AsHashtable
$base = "$($settings.server)".TrimEnd("/")
$token = if ($env:TESTOR_AGENT_TOKEN) { $env:TESTOR_AGENT_TOKEN }
         elseif ($settings.tokenFile) { (Get-Content -Raw -LiteralPath ([IO.Path]::Combine((Split-Path -Parent (Resolve-Path $Config)), (Expand $settings.tokenFile)))).Trim() }
         else { throw "no token: set TESTOR_AGENT_TOKEN or tokenFile in $Config" }
$home_ = if ($settings.home) { Expand $settings.home } else { Join-Path (Join-Path $HOME "test-run") ".testor" }
$skipCert = $settings.skipCertificateCheck -eq $true
$active = Join-Path $home_ "active"

$ErrorActionPreference = "SilentlyContinue"
$threads = [Environment]::ProcessorCount

if ($IsWindows) {
  # testor's own Windows sampler: its functions (Get-Static, Get-Sample), not its stdin loop.
  $sysinfo = @((Join-Path $PSScriptRoot "sysinfo.ps1"), (Join-Path $PSScriptRoot "../orchestrator/priv/sysinfo.ps1")) |
    Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
  if (-not $sysinfo) { Write-Warning "device: no sysinfo.ps1 beside $PSCommandPath; not reporting"; exit 0 }
  . $sysinfo
  function Get-Node([bool]$full, [int[]]$pids) { Get-Sample $full $pids }
  function Get-NodeStatic { $s = Get-Static; $s.platform = "windows"; $s }
} else {
  # --- Linux and macOS: what Testor.Device.Unix reads, in PowerShell --------------------------
  $state = @{}
  $clock = [Diagnostics.Stopwatch]::StartNew()
  $lastAt = $null
  $mac = $IsMacOS

  function Read-Text([string]$path) { try { [IO.File]::ReadAllText($path) } catch { "" } }
  # The program by its path: a function of the same name (Sysctl) would win over it otherwise.
  function Run([string]$name, [string[]]$argv) {
    $exe = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $exe) { return "" }
    try { $out = & $exe.Source @argv 2>$null; if ($LASTEXITCODE) { "" } else { ($out -join "`n").Trim() } } catch { "" }
  }
  function Int($text) {
    if ($null -eq $text) { return $null }
    $m = [regex]::Match("$text".Trim(), "^-?\d+")
    if ($m.Success) { [long]$m.Value } else { $null }
  }
  function Num($text) {
    $m = [regex]::Match("$text".Trim(), "^-?\d+(\.\d+)?")
    if ($m.Success) { [double]::Parse($m.Value, [Globalization.CultureInfo]::InvariantCulture) } else { 0.0 }
  }
  function Sysctl([string]$name) { $v = Run sysctl @("-n", $name); if ($v) { $v } else { $null } }
  # Per-second rate of a cumulative counter, from the previous sample.
  function Rate([string]$key, $value, $elapsed) {
    $prev = $state[$key]
    $state[$key] = $value
    if ($null -ne $prev -and $null -ne $elapsed -and $null -ne $value -and $value -ge $prev) { [math]::Round(($value - $prev) / $elapsed) } else { $null }
  }
  function Field([string]$text, [string]$key, [string]$sep = ":") {
    foreach ($line in $text -split "`n") {
      $parts = $line -split [regex]::Escape($sep), 2
      if ($parts.Count -eq 2 -and $parts[0].Trim() -eq $key) { return $parts[1].Trim() }
    }
    $null
  }
  function Iso([long]$unix) { [DateTimeOffset]::FromUnixTimeSeconds($unix).UtcDateTime.ToString("yyyy-MM-ddTHH:mm:ssZ") }
  function Timezone {
    $tz = (Read-Text "/etc/timezone").Trim()
    if ($tz) { return $tz }
    $link = (Get-Item "/etc/localtime" -ErrorAction SilentlyContinue).LinkTarget
    if ($link) { return ($link -split "zoneinfo/")[-1] }
    $env:TZ
  }
  function Meminfo {
    $m = @{}
    foreach ($line in (Read-Text "/proc/meminfo") -split "`n") {
      $parts = $line -split ":", 2
      if ($parts.Count -eq 2) { $m[$parts[0]] = [long](Int (($parts[1].Trim() -split "\s+")[0])) * 1024 }
    }
    $m
  }
  function CacheKB([int]$level) {
    foreach ($dir in Get-ChildItem "/sys/devices/system/cpu/cpu0/cache" -Directory -Filter "index*" -ErrorAction SilentlyContinue) {
      if ((Read-Text "$dir/level").Trim() -eq "$level" -and (Read-Text "$dir/type").Trim() -ne "Instruction") {
        return Int ((Read-Text "$dir/size").Trim().TrimEnd("K"))
      }
    }
    $null
  }
  function Dmi([string]$name) { $v = (Read-Text "/sys/devices/virtual/dmi/id/$name").Trim(); if ($v) { $v } else { $null } }
  function Nvidia([string[]]$fields) {
    if (-not (Get-Command nvidia-smi -ErrorAction SilentlyContinue)) { return @() }
    @((Run nvidia-smi @("--query-gpu=$($fields -join ',')", "--format=csv,noheader,nounits")) -split "`n" | Where-Object { $_ } |
      ForEach-Object { , @($_ -split "," | ForEach-Object { $_.Trim() }) })
  }
  function CgroupLimits([string]$root = "/sys/fs/cgroup") {
    $v2 = Test-Path "$root/cgroup.controllers"
    $ratio = { param($q, $p) if ($q -gt 0 -and $p -gt 0) { [math]::Round($q / $p, 2) } else { $null } }
    $cpus = if ($v2) {
      $f = (Read-Text "$root/cpu.max").Trim() -split "\s+"
      if ($f.Count -eq 2 -and $f[0] -ne "max") { & $ratio (Int $f[0]) (Int $f[1]) } else { $null }
    } else { & $ratio (Int (Read-Text "$root/cpu/cpu.cfs_quota_us")) (Int (Read-Text "$root/cpu/cpu.cfs_period_us")) }
    $memory = if ($v2) { Int (Read-Text "$root/memory.max") } else { Int (Read-Text "$root/memory/memory.limit_in_bytes") }
    if ($memory -and $memory -ge [math]::Pow(2, 60)) { $memory = $null }
    if ($cpus -or $memory) { [ordered]@{ cpus = $cpus; memory = $memory } } else { $null }
  }
  function CgroupUsage([string]$root = "/sys/fs/cgroup") {
    $out = @{}
    if (Test-Path "$root/cgroup.controllers") {
      $out.cgroupCurrent = Int (Read-Text "$root/memory.current")
      $out.cgroupPeak = Int (Read-Text "$root/memory.peak")
      $out.oomKills = Int (Field (Read-Text "$root/memory.events") "oom_kill" " ")
    } else {
      $out.cgroupCurrent = Int (Read-Text "$root/memory/memory.usage_in_bytes")
      $out.cgroupPeak = Int (Read-Text "$root/memory/memory.max_usage_in_bytes")
    }
    $clean = @{}; foreach ($k in $out.Keys) { if ($null -ne $out[$k]) { $clean[$k] = $out[$k] } }; $clean
  }

  # A plist's top dictionary (diskutil info -plist) as a table: strings, numbers, true/false.
  function Plist([string]$text) {
    $table = @{}
    try {
      $dict = ([xml]$text).plist.dict
      $nodes = @($dict.ChildNodes)
      for ($i = 0; $i -lt $nodes.Count - 1; $i++) {
        if ($nodes[$i].Name -ne "key") { continue }
        $v = $nodes[$i + 1]
        $table[$nodes[$i].InnerText] = switch ($v.Name) { "true" { $true } "false" { $false } "integer" { [long]$v.InnerText } default { $v.InnerText } }
      }
    } catch { }
    $table
  }
  # macOS: bytes read and written since boot by every disk (IOBlockStorageDriver's statistics).
  function MacDiskBytes {
    $read = 0L; $write = 0L
    foreach ($m in [regex]::Matches((Run ioreg @("-c", "IOBlockStorageDriver", "-r", "-k", "Statistics", "-d", "1")), '"Bytes \((Read|Write)\)"=(\d+)')) {
      if ($m.Groups[1].Value -eq "Read") { $read += [long]$m.Groups[2].Value } else { $write += [long]$m.Groups[2].Value }
    }
    @{ read = $read; write = $write }
  }
  function Get-NodeStatic {
    $pwshVersion = $PSVersionTable.PSVersion.ToString()
    if ($mac) {
      $total = Int (Sysctl "hw.memsize")
      $boot = [regex]::Match("$(Sysctl 'kern.boottime')", "sec = (\d+)")
      $gpus = @()
      $profile = Run system_profiler @("SPDisplaysDataType", "-json")
      if ($profile) {
        try { $gpus = @(($profile | ConvertFrom-Json).SPDisplaysDataType | ForEach-Object { [ordered]@{ name = $(if ($_.sppci_model) { $_.sppci_model } else { $_._name }); driver = "$($_.spdisplays_vendor)" -replace "^sppci_vendor_", ""; vram = $_.spdisplays_vram } }) } catch { }
      }
      # The physical disks (diskutil list physical): model, SSD or not, bus and size.
      $disks = @(foreach ($m in [regex]::Matches((Run diskutil @("list", "physical")), "(?m)^/dev/(disk\d+)")) {
        $info = Plist (Run diskutil @("info", "-plist", $m.Groups[1].Value))
        if ($info.Count) {
          [ordered]@{
            name = $(if ($info.MediaName) { $info.MediaName } else { "$($m.Groups[1].Value) ($($info.BusProtocol))" })
            media = $(if ($info.SolidState) { "SSD" } else { "HDD" }); bus = $info.BusProtocol; size = $info.TotalSize
            health = $(if ($info.SMARTStatus) { $info.SMARTStatus } else { $null })
          }
        }
      })
      $div = { param($v, $d) if ($null -ne $v) { [long][math]::Floor($v / $d) } else { $null } }
      return [ordered]@{
        type = "static"; host = [Net.Dns]::GetHostName(); platform = "macos"
        os = [ordered]@{
          name = "$(Run sw_vers @('-productName')) $(Run sw_vers @('-productVersion'))"; version = Run sw_vers @("-productVersion")
          build = Run sw_vers @("-buildVersion"); architecture = Run uname @("-m"); installedAt = $null
          bootedAt = $(if ($boot.Success) { Iso ([long]$boot.Groups[1].Value) }); locale = $env:LANG; timezone = Timezone; powershell = $pwshVersion
        }
        machine = [ordered]@{ manufacturer = "Apple"; model = Sysctl "hw.model"; bios = $null }
        cpu = [ordered]@{
          name = Sysctl "machdep.cpu.brand_string"; cores = Int (Sysctl "hw.physicalcpu")
          threads = $(if ($t = Int (Sysctl "hw.logicalcpu")) { $t } else { $threads })
          maxMHz = & $div (Int (Sysctl "hw.cpufrequency_max")) 1000000
          l2KB = & $div (Int (Sysctl "hw.l2cachesize")) 1024; l3KB = & $div (Int (Sysctl "hw.l3cachesize")) 1024
        }
        memory = [ordered]@{ total = $total; installed = $total; modules = @() }
        gpus = $gpus; disks = $disks
      }
    }
    $meminfo = Meminfo
    $cpuinfo = Read-Text "/proc/cpuinfo"
    $pairs = @($cpuinfo -split "`n`n" | Where-Object { $_.Trim() } | ForEach-Object { "$(Field $_ 'physical id')/$(Field $_ 'core id')" } | Sort-Object -Unique)
    $osRelease = @{}
    foreach ($line in (Read-Text "/etc/os-release") -split "`n") { $p = $line -split "=", 2; if ($p.Count -eq 2) { $osRelease[$p[0]] = $p[1].Trim('"') } }
    $uptime = Num (((Read-Text "/proc/uptime").Trim() -split "\s+")[0])
    $gpus = @(Nvidia @("name", "driver_version", "memory.total") | ForEach-Object { [ordered]@{ name = $_[0]; driver = $_[1]; adapterRAM = [long](Int $_[2]) * 1048576 } })
    if (-not $gpus.Count -and (Get-Command lspci -ErrorAction SilentlyContinue)) {
      $gpus = @((Run lspci @()) -split "`n" | Where-Object { $_ -match "VGA|3D controller|Display controller" } | ForEach-Object { [ordered]@{ name = ($_ -split ": ", 2)[-1]; driver = $null } })
    }
    $disks = @()
    if (Get-Command lsblk -ErrorAction SilentlyContinue) {
      $disks = @((Run lsblk @("-dbno", "NAME,SIZE,ROTA,TRAN,MODEL")) -split "`n" | Where-Object { $_ } | ForEach-Object {
        $f = $_.Trim() -split "\s+", 5
        if ($f.Count -ge 4 -and $f[0] -notmatch "^(loop|ram|zram)") {
          $model = if ($f.Count -eq 5) { $f[4].Trim() } else { "" }
          [ordered]@{ name = $(if ($model) { $model } else { $f[0] }); media = $(if ($f[2] -eq "1") { "HDD" } else { "SSD" }); bus = $f[3]; size = Int $f[1]; health = $null }
        }
      })
    }
    $maxKHz = Int (Read-Text "/sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq")
    [ordered]@{
      type = "static"; host = [Net.Dns]::GetHostName(); platform = "linux"
      os = [ordered]@{
        name = $(if ($osRelease.PRETTY_NAME) { $osRelease.PRETTY_NAME } else { "Linux" }); version = (Read-Text "/proc/sys/kernel/osrelease").Trim()
        build = $null; architecture = Run uname @("-m"); installedAt = $null
        bootedAt = $(if ($uptime) { [DateTime]::UtcNow.AddSeconds(-[math]::Round($uptime)).ToString("yyyy-MM-ddTHH:mm:ssZ") }); locale = $env:LANG; timezone = Timezone; powershell = $pwshVersion
      }
      machine = [ordered]@{ manufacturer = Dmi "sys_vendor"; model = Dmi "product_name"; bios = Dmi "bios_version" }
      cpu = [ordered]@{
        name = $(foreach ($n in (Field $cpuinfo "model name"), (Field $cpuinfo "Model"), (Run uname @("-p"))) { if ($n) { $n; break } })
        cores = $(if ($pairs.Count -gt 1) { $pairs.Count } else { $threads }); threads = $threads
        maxMHz = $(if ($maxKHz) { [long][math]::Floor($maxKHz / 1000) }); l2KB = CacheKB 2; l3KB = CacheKB 3
      }
      memory = [ordered]@{ total = $meminfo.MemTotal; installed = $meminfo.MemTotal; modules = @() }
      limits = CgroupLimits; gpus = $gpus; disks = $disks
    }
  }

  # Every process: pid, parent, name, CPU (share of the machine since the last sample), memory.
  function Get-Procs($elapsed) {
    if ($mac) {
      return @((Run ps @("-A", "-o", "pid=,ppid=,%cpu=,rss=,comm=")) -split "`n" | ForEach-Object {
        $f = $_.Trim() -split "\s+", 5
        if ($f.Count -eq 5) { [pscustomobject]@{ pid = [int](Int $f[0]); parent = [int](Int $f[1]); name = Split-Path -Leaf $f[4]; cpu = (Num $f[2]); mem = [long](Int $f[3]) * 1024; threads = $null } }
      })
    }
    $page = if ($state.page) { $state.page } else { $state.page = $(if ($p = Int (Run getconf @("PAGESIZE"))) { $p } else { 4096 }); $state.page }
    $previous = if ($state.procs) { $state.procs } else { @{} }
    $ticks = @{}
    $list = foreach ($dir in [IO.Directory]::EnumerateDirectories("/proc")) {
      $name = [IO.Path]::GetFileName($dir)
      if ($name -notmatch "^\d+$") { continue }
      $stat = Read-Text "$dir/stat"
      if (-not $stat) { continue }
      # pid (comm) state ppid ...: comm may hold spaces and parentheses.
      $open = $stat.IndexOf("("); $close = $stat.LastIndexOf(")")
      $f = $stat.Substring($close + 2) -split "\s+"
      $pid_ = [int]$name
      $t = [long](Int $f[11]) + [long](Int $f[12])
      $ticks[$pid_] = $t
      $cpu = if ($previous.ContainsKey($pid_) -and $elapsed -and $t -ge $previous[$pid_]) { [math]::Round(100 * ($t - $previous[$pid_]) / 100 / $elapsed / $threads, 1) } else { 0.0 }
      [pscustomobject]@{ pid = $pid_; parent = [int](Int $f[1]); name = $stat.Substring($open + 1, $close - $open - 1); cpu = $cpu; mem = [long](Int $f[21]) * $page; threads = Int $f[17] }
    }
    $state.procs = $ticks
    @($list)
  }

  function Get-Volumes {
    @((Run df @("-Pk")) -split "`n" | Select-Object -Skip 1 | ForEach-Object {
      $f = $_.Trim() -split "\s+"
      if ($f.Count -ge 6 -and ($size = Int $f[1]) -ne $null -and ($free = Int $f[3]) -ne $null) {
        [ordered]@{ drive = ($f[5..($f.Count - 1)] -join " "); fs = $f[0]; size = $size * 1024; free = $free * 1024; label = $null }
      }
    } | Where-Object { $_.fs -like "/dev/*" -and $_.fs -notlike "/dev/loop*" -and -not ($_.drive -like "/System/Volumes/*" -and $_.drive -ne "/System/Volumes/Data") } |
      Group-Object { $_.fs } | ForEach-Object { $_.Group[0] })
  }

  function Get-Battery {
    if ($mac) {
      $m = [regex]::Match((Run pmset @("-g", "batt")), "(\d+)%;\s*([^;]+);\s*(?:(\d+):(\d+) remaining)?")
      if (-not $m.Success) { return $null }
      return [ordered]@{ charge = [int]$m.Groups[1].Value; status = $m.Groups[2].Value.Trim(); minutes = $(if ($m.Groups[3].Success) { [int]$m.Groups[3].Value * 60 + [int]$m.Groups[4].Value }) }
    }
    $dir = Get-ChildItem "/sys/class/power_supply" -Filter "BAT*" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($dir) { [ordered]@{ charge = Int (Read-Text "$dir/capacity"); status = (Read-Text "$dir/status").Trim().ToLower(); minutes = $null } } else { $null }
  }

  function Get-Node([bool]$full, [int[]]$pids) {
    $now = $clock.Elapsed.TotalSeconds
    $elapsed = if ($null -ne $script:lastAt) { [math]::Max($now - $script:lastAt, 0.001) } else { $null }
    $script:lastAt = $now
    if ($mac) {
      $total = Int (Sysctl "hw.memsize")
      $vmOut = Run vm_stat @()
      $pageMatch = [regex]::Match($vmOut, "page size of (\d+) bytes")
      $page = if ($pageMatch.Success) { [long]$pageMatch.Groups[1].Value } else { 4096 }
      $vm = @{}
      foreach ($line in $vmOut -split "`n") { $p = $line -split ":", 2; if ($p.Count -eq 2) { $vm[$p[0].Trim()] = Int ($p[1].Trim().TrimEnd(".")) } }
      $available = ([long]$vm["Pages free"] + [long]$vm["Pages inactive"] + [long]$vm["Pages speculative"] + [long]$vm["Pages purgeable"]) * $page
      $procs = Get-Procs $elapsed
      $bytes = MacDiskBytes
      # iostat -Id: per disk, KB/t, transfers and MB since boot.
      $io = 0
      $ioLines = @((Run iostat @("-Id")) -split "`n" | Where-Object { $_.Trim() })
      if ($ioLines.Count -ge 3) { $v = $ioLines[2].Trim() -split "\s+"; for ($i = 2; $i -lt $v.Count; $i += 3) { $io += Num $v[$i] }; $io = [long][math]::Round($io * 1048576) }
      $seenNic = @{}
      $network = @(foreach ($line in (Run netstat @("-ibn")) -split "`n" | Select-Object -Skip 1) {
        $f = $line.Trim() -split "\s+"
        if ($f.Count -ge 10 -and $f[2] -like "<Link#*" -and $f[0] -like "en*" -and -not $seenNic[$f[0]]) {
          $seenNic[$f[0]] = $true
          [ordered]@{ name = $f[0]; rx = Rate "rx:$($f[0])" ([long](Int $f[-5])) $elapsed; tx = Rate "tx:$($f[0])" ([long](Int $f[-2])) $elapsed; bandwidth = 0 }
        }
      })
      $out = [ordered]@{
        cpu = [math]::Round([math]::Min(100.0, ($procs | Measure-Object -Property cpu -Sum).Sum / $threads), 1)
        cores = @(); processes = $procs.Count; threads = $null; queue = $null
        memory = [ordered]@{
          available = $available; committed = $(if ($total) { $total - $available }); commitLimit = $total
          cache = [long]$vm["File-backed pages"] * $page; pagesPerSec = Rate "swaps" ([long]$vm["Swapins"] + [long]$vm["Swapouts"]) $elapsed
        }
        disk = [ordered]@{ read = Rate "disk:read" $bytes.read $elapsed; write = Rate "disk:write" $bytes.write $elapsed; io = Rate "io" $io $elapsed; active = $null }
        network = $network
      }
      # The GPU's busy share and the memory it uses (ioreg's IOAccelerator), with the full sample
      # as on Windows.
      if ($full) {
        $accel = Run ioreg @("-r", "-d", "1", "-c", "IOAccelerator")
        $util = [regex]::Match($accel, '"Device Utilization %"=(\d+)')
        $used = [regex]::Match($accel, '"In use system memory"=(\d+)')
        if ($util.Success) {
          $out.gpu = [ordered]@{ util = [double]$util.Groups[1].Value; engines = [ordered]@{}; dedicated = 0; shared = $(if ($used.Success) { [double]$used.Groups[1].Value } else { 0 }) }
        }
      }
      # ps reports a process's CPU as a share of one core; the machine's is a share of all.
      if ($full) { foreach ($p in $procs) { $p.cpu = [math]::Round($p.cpu / $threads, 1) } }
    } else {
      $stat = Read-Text "/proc/stat"
      $cpuPct = @{}
      $names = @()
      foreach ($line in $stat -split "`n" | Where-Object { $_ -like "cpu*" }) {
        $f = $line -split "\s+"
        $values = @($f[1..[math]::Min(8, $f.Count - 1)] | ForEach-Object { [long]$_ })
        $sum = ($values | Measure-Object -Sum).Sum
        $idle = $values[3] + $(if ($values.Count -gt 4) { $values[4] } else { 0 })
        $prev = $state["cpu:$($f[0])"]
        $cpuPct[$f[0]] = if ($prev -and $sum -gt $prev[0]) { [math]::Round(100 * (1 - ($idle - $prev[1]) / ($sum - $prev[0])), 1) } else { $null }
        $state["cpu:$($f[0])"] = @($sum, $idle)
        $names += $f[0]
      }
      $meminfo = Meminfo
      $vmstat = @{}; foreach ($line in (Read-Text "/proc/vmstat") -split "`n") { $p = $line -split " ", 2; if ($p.Count -eq 2) { $vmstat[$p[0]] = $p[1] } }
      $whole = "^(sd[a-z]+|nvme\d+n\d+|vd[a-z]+|xvd[a-z]+|hd[a-z]+|mmcblk\d+)$"
      $rb = 0L; $wb = 0L; $ticks = 0L
      foreach ($line in (Read-Text "/proc/diskstats") -split "`n") {
        $f = $line.Trim() -split "\s+"
        if ($f.Count -ge 13 -and $f[2] -match $whole) { $rb += [long]$f[5] * 512; $wb += [long]$f[9] * 512; $ticks = [math]::Max($ticks, [long]$f[12]) }
      }
      $active = Rate "disk_ticks" $ticks $elapsed
      $network = @(foreach ($line in (Read-Text "/proc/net/dev") -split "`n" | Select-Object -Skip 2) {
        $p = $line -split ":", 2
        if ($p.Count -ne 2) { continue }
        $name = $p[0].Trim(); $f = $p[1].Trim() -split "\s+"
        if ($name -eq "lo" -or $f.Count -lt 9) { continue }
        $speed = Int (Read-Text "/sys/class/net/$name/speed")
        [ordered]@{ name = $name; rx = Rate "rx:$name" ([long]$f[0]) $elapsed; tx = Rate "tx:$name" ([long]$f[8]) $elapsed; bandwidth = $(if ($speed -gt 0) { $speed * 1000000 } else { 0 }) }
      })
      $load = (Read-Text "/proc/loadavg").Trim() -split "\s+"
      $memory = [ordered]@{
        available = $meminfo.MemAvailable; committed = $meminfo.Committed_AS; commitLimit = $meminfo.CommitLimit; cache = $meminfo.Cached
        pagesPerSec = Rate "swaps" ([long](Int $vmstat.pswpin) + [long](Int $vmstat.pswpout)) $elapsed
      }
      $usage = CgroupUsage; foreach ($k in $usage.Keys) { $memory[$k] = $usage[$k] }
      $out = [ordered]@{
        cpu = $cpuPct["cpu"]; cores = @($names | Where-Object { $_ -ne "cpu" } | ForEach-Object { $cpuPct[$_] })
        processes = @([IO.Directory]::EnumerateDirectories("/proc") | Where-Object { [IO.Path]::GetFileName($_) -match "^\d+$" }).Count
        threads = $(if ($load.Count -ge 4) { Int (($load[3] -split "/")[-1]) }); queue = Int (Field $stat "procs_running" " ")
        memory = $memory
        disk = [ordered]@{ read = Rate "disk_read" $rb $elapsed; write = Rate "disk_write" $wb $elapsed; active = $(if ($null -ne $active) { [math]::Min(100.0, [math]::Round($active / 10, 1)) }) }
        network = $network
      }
      if ($full) {
        $load = @(Nvidia @("utilization.gpu", "memory.used"))
        $out.gpu = if ($load.Count) { [ordered]@{ util = Num $load[0][0]; engines = @{}; dedicated = [long](Int $load[0][1]) * 1048576; shared = $null } } else { [ordered]@{ util = $null; engines = @{}; dedicated = $null; shared = $null } }
        $procs = Get-Procs $elapsed
      }
    }
    if ($full) {
      $public = { param($p) [ordered]@{ pid = $p.pid; parent = $p.parent; name = $p.name; cpu = $p.cpu; mem = $p.mem; ws = $p.mem; threads = $p.threads; handles = $null; run = $null } }
      $top = @(@($procs | Sort-Object cpu -Descending | Select-Object -First 15) + @($procs | Sort-Object mem -Descending | Select-Object -First 15) |
        Group-Object pid | ForEach-Object { $_.Group[0] } | Sort-Object cpu -Descending | ForEach-Object { & $public $_ })
      # Each run's process tree: its PowerShell and everything under it.
      $children = @{}; foreach ($p in $procs) { if (-not $children[$p.parent]) { $children[$p.parent] = [Collections.Generic.List[object]]::new() }; $children[$p.parent].Add($p) }
      $byPid = @{}; foreach ($p in $procs) { $byPid[$p.pid] = $p }
      $runs = [ordered]@{}
      foreach ($root in $pids) {
        if (-not $byPid.ContainsKey($root)) { continue }
        $tree = [Collections.Generic.List[object]]::new(); $queue = [Collections.Generic.Queue[int]]::new(); $queue.Enqueue($root); $seen = @{ $root = $true }
        while ($queue.Count) { $p = $queue.Dequeue(); $tree.Add($byPid[$p]); foreach ($c in @($children[$p])) { if ($c -and -not $seen[$c.pid]) { $seen[$c.pid] = $true; $queue.Enqueue($c.pid) } } }
        $runs["$root"] = [ordered]@{
          processes = $tree.Count; cpu = [math]::Round(($tree | Measure-Object cpu -Sum).Sum, 1); mem = [long]($tree | Measure-Object mem -Sum).Sum
          top = @($tree | Sort-Object cpu -Descending | Select-Object -First 5 | ForEach-Object name)
        }
      }
      $out.top = $top; $out.runs = $runs; $out.handles = $null; $out.volumes = Get-Volumes; $out.battery = Get-Battery
    }
    $out.type = "sample"; $out.full = $full; $out.at = [DateTime]::UtcNow.ToString("o")
    $out
  }
}

# The jobs running here: <home>/active/<job id> holds its run's pid (agent.ps1 writes and removes it).
function Get-ActiveJobs {
  $jobs = @{}
  foreach ($file in Get-ChildItem -LiteralPath $active -File -ErrorAction SilentlyContinue) {
    $pid_ = Int (Get-Content -Raw -LiteralPath $file.FullName)
    if ($pid_) { $jobs[$file.Name] = [int]$pid_ }
  }
  $jobs
}
if (-not (Get-Command Int -ErrorAction SilentlyContinue)) {
  function Int($text) { $m = [regex]::Match("$text".Trim(), "^-?\d+"); if ($m.Success) { [long]$m.Value } else { $null } }
}

function Send-Report($body) {
  $json = $body | ConvertTo-Json -Depth 8 -Compress
  Invoke-RestMethod -Method Put -Uri "$base/api/v1/agent/device" -Headers @{ Authorization = "Bearer $token" } `
    -ContentType "application/json" -Body $json -SkipCertificateCheck:$skipCert -TimeoutSec 30 -ErrorAction Stop
}

# -Once: a full sample (processes, volumes, the jobs), as when the dashboard is watched.
$full = [bool]$Once
$intervalMs = 15000
$staticAt = $null
$count = 0
while ($true) {
  if ($Parent -and -not (Get-Process -Id $Parent -ErrorAction SilentlyContinue)) { exit 0 }
  $body = @{}
  try {
    if (-not $staticAt -or ((Get-Date) - $staticAt).TotalHours -ge 1) { $body.static = Get-NodeStatic; $staticAt = Get-Date }
    $jobs = Get-ActiveJobs
    $sample = Get-Node $full @($jobs.Values)
    # Each job's process tree, by job id: what the dashboard shows beside a running run.
    if ($full -and $sample.runs) {
      # A plain table by pid text: an ordered dictionary's ["123"] is its 124th entry, not key "123".
      $trees = @{}; foreach ($entry in $sample.runs.GetEnumerator()) { $trees["$($entry.Key)"] = $entry.Value }
      $byJob = [ordered]@{}
      foreach ($id in $jobs.Keys) { $tree = $trees["$($jobs[$id])"]; if ($tree) { $byJob[$id] = $tree } }
      $sample.jobs = $byJob
    }
    $count++
    # Rates need two samples: the first report carries none, so the second comes a second later.
    if ($count -gt 1 -or $Once) { $body.sample = $sample }
    if ($body.Count) {
      $answer = Send-Report $body
      if ($null -ne $answer.full) { $full = [bool]$answer.full }
      # testor has no static of this machine (it restarted): it goes with the next report.
      if ($answer.static -eq $true -and -not $body.static) { $staticAt = $null }
      if ($answer.intervalMs -ge 1000) { $intervalMs = [int]$answer.intervalMs }
    }
  } catch {
    [Console]::Error.WriteLine("[$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))] device: $($_.Exception.Message)")
    $staticAt = $(if ($body.static) { $null } else { $staticAt })
  }
  if ($Once) { break }
  Start-Sleep -Milliseconds $(if ($count -lt 2) { 1000 } else { $intervalMs })
}
