# Loaded by the existing per-user sync task. No global environment changes.
function Get-ProxyDesktopMain($Package) {
    $exe = Join-Path $Package.InstallLocation 'app\ChatGPT.exe'
    $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
    Get-CimInstance Win32_Process -Filter "Name='ChatGPT.exe' AND SessionId=$session" |
        Where-Object { $_.ExecutablePath -eq $exe -and $_.CommandLine -and $_.CommandLine -notmatch '(?:^|\s)--type=' }
}

function Get-ProxyStartupState($Desktop, $Logs, [datetime]$Now = [DateTime]::UtcNow) {
    $start = $Desktop.CreationDate.ToUniversalTime()
    $days = @($start, $Now.AddDays(-1), $Now) |
        ForEach-Object { $_.ToString('yyyy/MM/dd', [Globalization.CultureInfo]::InvariantCulture) } |
        Sort-Object -Unique
    $files = foreach ($day in $days) {
        $folder = Join-Path $Logs $day
        if (Test-Path -LiteralPath $folder) {
            Get-ChildItem -LiteralPath $folder -Filter 'codex-desktop-*-t0-*.log' -File |
                Where-Object { $_.LastWriteTimeUtc -ge $start.AddSeconds(-1) }
        }
    }
    # Main process and app-server host write different files with one run UUID.
    $main = $files | Where-Object { $_.Name -like "*-$($Desktop.ProcessId)-t0-*" } |
        Sort-Object CreationTimeUtc | Select-Object -First 1
    if (!$main -or $main.Name -notmatch '^(codex-desktop-[a-f0-9-]{36})-') { return 'waiting' }
    $prefix = $Matches[1]
    $paths = @($files | Where-Object Name -like "$prefix-*" | Select-Object -ExpandProperty FullName)
    $success = 'hostId=durable .*next=connected\b|hostId=durable .* state=connected\b'
    $errorPattern = 'app_server_connection\.websocket_error .*hostKind=durable\b'
    $activity = 'method=turn/start |dynamic_app_tool_renderer_execution_started'
    $failures = @{}
    $recentActivity = $false
    foreach ($hit in Select-String -LiteralPath $paths -Pattern $success,$errorPattern,$activity) {
        $line = $hit.Line
        if ($line -notmatch '^(\d{4}-\d\d-\d\dT[\d:.]+Z) ') { continue }
        $stamp = [DateTimeOffset]::Parse($Matches[1]).UtcDateTime
        if ($stamp -lt $start -or $stamp -gt $Now) { continue }
        if ($line -match $success) { return 'connected' }
        if ($line -match $activity -and $stamp -gt $now.AddSeconds(-20)) { $recentActivity = $true }
        if ($line -match $errorPattern -and $line -match ' connectionId=(\d+) ') {
            $failures[$Matches[1]] = $stamp
        }
    }
    if ($recentActivity) { return 'busy' }
    if ($failures.Count -ge 2 -and ($failures.Values | Sort-Object -Descending | Select-Object -First 1) -gt $now.AddMinutes(-2)) {
        return 'failed'
    }
    return 'waiting'
}

function Write-ProxyEvent([string]$Event) {
    Add-Content -LiteralPath "$PSScriptRoot\repair.log" -Encoding UTF8 -Value ("{0:o} proxy-recovery {1}" -f [DateTimeOffset]::Now,$Event)
}

function Save-ProxyRecord($Record) {
    $file = "$PSScriptRoot\proxy-session.json"
    $tmp = "$file.$PID.tmp"
    try {
        [IO.File]::WriteAllText($tmp, ($Record | ConvertTo-Json -Compress))
        if ([IO.File]::Exists($file)) {
            [IO.File]::Replace($tmp,$file,[System.Management.Automation.Language.NullString]::Value)
        } else { [IO.File]::Move($tmp,$file) }
    } finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
}

function Invoke-ProxyUpdateRecovery($Package) {
    if ($Package.PackageFamilyName -ne 'OpenAI.Codex_2p2nqsd0c76g0' -or $Package.Status -ne 'Ok') { return }
    if ($env:CODEX_HOME -and $env:CODEX_HOME.TrimEnd('\') -ne (Join-Path $env:USERPROFILE '.codex')) { return }
    $main = @(Get-ProxyDesktopMain $Package)
    $version = $Package.Version.ToString()
    $file = "$PSScriptRoot\proxy-session.json"
    $launcher = "$PSScriptRoot\Start-ChatGPTWithProxy.ps1"
    $prior = if (Test-Path -LiteralPath $file) { Get-Content -Raw -LiteralPath $file | ConvertFrom-Json }
    if (!$main.Count -and $prior.state -eq 'relaunch' -and $prior.version -eq $version) {
        # Retry a single launch if the alias failed or the task ended after exit.
        if ((Get-Item -LiteralPath $file).LastWriteTimeUtc -gt [DateTime]::UtcNow.AddMinutes(-3)) {
            & $launcher -Preflight | Out-Null
            $prior.state = 'retried'
            Save-ProxyRecord $prior
            & $launcher
            Write-ProxyEvent "retried-launch version=$version"
        }
        return
    }
    if ($main.Count -ne 1) { return }
    $desktop = $main[0]
    $start = $desktop.CreationDate.ToUniversalTime()
    $key = "$($desktop.ProcessId)-$($start.Ticks)"
    $logs = Join-Path $env:LOCALAPPDATA "Packages\$($Package.PackageFamilyName)\LocalCache\Local\Codex\Logs"
    if ($prior.key -eq $key) {
        if ($prior.state -ne 'checking') { return }
    } else {
        if ($prior.version -eq $version -and $prior.state -in 'requested','relaunch','launched','retried' -and
            (Get-Item -LiteralPath $file).LastWriteTimeUtc -gt [DateTime]::UtcNow.AddMinutes(-5)) {
            $prior.key = $key
            $prior.state = 'replacement'
            Save-ProxyRecord $prior
            Write-ProxyEvent "replacement pid=$($desktop.ProcessId) version=$version"
            return
        }
        $updated = $desktop.CommandLine -match '(?:^|\s)--codex-update-attempt(?:=|\s|$)' -or ($prior.version -and $prior.version -ne $version)
        $otherProfile = $false
        if ($desktop.CommandLine -match '(?:^|\s)--user-data-dir=(?:"([^"]+)"|(\S+))') {
            $profileDir = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
            $otherProfile = $profileDir -ne (Join-Path $env:APPDATA 'Codex\web\Codex')
        }
        $state = if ($updated -and !$otherProfile) { 'checking' } else { 'normal' }
        $prior = [pscustomobject]@{ key=$key; version=$version; state=$state }
        Save-ProxyRecord $prior
        Write-ProxyEvent "version=$version pid=$($desktop.ProcessId) state=$state"
        if ($state -eq 'normal') { return }
    }
    $health = Get-ProxyStartupState $desktop $logs
    if ($health -eq 'connected') {
        $prior.state = 'connected'
        Save-ProxyRecord $prior
        Write-ProxyEvent "connected version=$version"
        return
    }
    # Transient network outages during startup have recovered after 145 s.
    if ($health -ne 'failed' -or $start -gt [DateTime]::UtcNow.AddMinutes(-3)) { return }
    $settings = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    if ($settings.ProxyEnable -ne 1) { return }
    & $launcher -Preflight | Out-Null
    $node = Join-Path $Package.InstallLocation 'app\resources\cua_node\bin\node.exe'
    Add-Type -Path "$PSScriptRoot\ProxyRestartManager.cs"
    $process = Get-Process -Id $desktop.ProcessId
    if ($process.Path -ne $desktop.ExecutablePath -or [math]::Abs(($process.StartTime.ToUniversalTime() - $start).TotalMilliseconds) -gt 1) { return }
    if ((Get-ProxyStartupState $desktop $logs) -ne 'failed') { return }
    $idle = & $node --no-warnings "$PSScriptRoot\Test-Idle.cjs" ([DateTimeOffset]$start).ToUnixTimeSeconds()
    if ($LASTEXITCODE -ne 0 -or $idle -ne 'idle' -or $process.HasExited) { return }
    # Never force an exit. Persist the attempt before requesting shutdown.
    $prior.state = 'requested'
    Save-ProxyRecord $prior
    $result = [ProxyRestartManager]::RequestGracefulExit($process.Id,$process.StartTime.ToFileTimeUtc())
    if (!$process.WaitForExit(10000)) {
        Write-ProxyEvent "graceful-exit deferred pid=$($process.Id) result=$result"
        return
    }
    if (@(Get-ProxyDesktopMain $Package).Count) { return }
    $prior.state = 'relaunch'
    Save-ProxyRecord $prior
    & $launcher
    $prior.state = 'launched'
    Save-ProxyRecord $prior
    Write-ProxyEvent "requested-launch version=$version previousPid=$($process.Id) exitResult=$result"
}
