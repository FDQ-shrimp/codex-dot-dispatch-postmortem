# State is scoped to one interactive desktop instance. No global proxy edits.
function Get-ProxyDesktopMain($Package) {
    $exe = Join-Path $Package.InstallLocation 'app\ChatGPT.exe'
    $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
    Get-CimInstance Win32_Process -Filter "Name='ChatGPT.exe' AND SessionId=$session" |
        Where-Object { $_.ExecutablePath -eq $exe -and $_.CommandLine -and $_.CommandLine -notmatch '(?:^|\s)--type=' }
}

function Get-ProxyHealth($Desktop, $Logs, [datetime]$Now = [DateTime]::UtcNow) {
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
    $main = $files | Where-Object { $_.Name -like "*-$($Desktop.ProcessId)-t0-*" } |
        Sort-Object CreationTimeUtc | Select-Object -First 1
    if (!$main -or $main.Name -notmatch '^(codex-desktop-[a-f0-9-]{36})-') { return }
    $prefix = $Matches[1]
    $success = 'hostId=durable .*next=connected\b|hostId=durable .* state=connected\b'
    $errorPattern = 'app_server_connection\.websocket_error .*hostKind=durable\b'
    $activity = 'method=(turn/start|turn/steer|callTool|thread/resume)\b|dynamic_app_tool_renderer_execution_started'
    $executor = '\[tpp-local-executor\] (?:Local Work executor |Starting Local Work executor)'
    $recent = $Now.AddMinutes(-5)
    $paths = @($files | Where-Object { $_.Name -like "$prefix-*" -and $_.LastWriteTimeUtc -ge $recent } |
        Select-Object -ExpandProperty FullName)
    if (!$paths.Count) { return }
    # Sort matching events from the main and app-server logs by UTC, not file order.
    $events = foreach ($hit in Select-String -LiteralPath $paths -Pattern $success,$errorPattern,$activity,$executor -Encoding UTF8) {
        if ($hit.Line -notmatch '^(\d{4}-\d\d-\d\dT[\d:.]+Z) ') { continue }
        $stamp = [DateTimeOffset]::Parse($Matches[1]).UtcDateTime
        if ($stamp -ge $start -and $stamp -ge $recent -and $stamp -le $Now) {
            [pscustomobject]@{ stamp=$stamp; line=$hit.Line; number=$hit.LineNumber }
        }
    }
    $failures = @{}
    $firstFailure = $lastFailure = $lastSample = $lastHeartbeat = [datetime]::MinValue
    $busy = $false
    $episode = ''
    $samples = $age = 0
    $durable = 'unknown'
    $dot = 'unknown'
    foreach ($event in ($events | Sort-Object stamp,number)) {
        $line = $event.line
        $stamp = $event.stamp
        if ($line -match $activity -and $stamp -gt $Now.AddSeconds(-45)) { $busy = $true }
        if ($line -match $success) { $failures.Clear(); $durable = 'connected' }
        if ($line -match $errorPattern -and $line -match ' connectionId=(\d+) ') {
            if (!$failures.Count -or ($stamp - $lastFailure).TotalSeconds -gt 120) {
                $firstFailure = $stamp
                $failures.Clear()
            }
            $failures[$Matches[1]] = $stamp
            $lastFailure = $stamp
        }
        if ($line -notmatch $executor) { continue }
        if ($line -match 'connected to rendezvous|outcome=recovered|connectedMs=[1-9]') {
            $dot = 'connected'
            $lastHeartbeat = $stamp
            $samples = 0
        } elseif ($line -match 'event=episode_finished|event=lifecycle_stop|event=episode_started|Starting Local Work executor') {
            $samples = 0
            $dot = 'waiting'
        } elseif ($line -match 'event=sample\b' -and $line -match 'connectedMs=0(?:\.0+)?\s' -and
                  $line -match 'episodeSequence=(\d+)\b' -and $line -match 'phase=(initial|reconnect)\b' -and
                  $line -match '\bopenAgeMs=(\d+(?:\.\d+)?)\b') {
            $age = [double]::Parse($Matches[1],[Globalization.CultureInfo]::InvariantCulture)
            $id = [regex]::Match($line,'episodeSequence=(\d+)').Groups[1].Value
            if ($id -ne $episode -or ($stamp - $lastSample).TotalSeconds -gt 100) { $samples = 0 }
            $episode = $id
            if ($stamp -ne $lastSample) { $samples++ }
            $lastSample = $stamp
            $dot = 'waiting'
        }
    }
    if ($failures.Count -ge 2 -and $lastFailure -gt $Now.AddMinutes(-2) -and
        $firstFailure -le $Now.AddMinutes(-3)) { $durable = 'failed' }
    if ($samples -ge 2 -and $age -ge 180000 -and $lastSample -gt $Now.AddSeconds(-100)) { $dot = 'stalled' }
    if ($dot -eq 'connected' -and $lastHeartbeat -lt $Now.AddSeconds(-100)) { $dot = 'unknown' }
    [pscustomobject]@{ Durable=$durable; Dot=$dot; Busy=$busy }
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

function Test-ProxyRoute([string]$Uri) {
    # Only when a recovery is pending. No credentials, cookies, redirects or direct fallback.
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (!(Test-Path -LiteralPath $curl)) { return $false }
    $reply = & $curl -q --silent --max-time 8 --noproxy 'no-bypass.invalid' --proxy $Uri --output NUL --write-out '%{http_connect}:%{http_code}' 'https://chatgpt.com/robots.txt'
    return ($LASTEXITCODE -eq 0 -and $reply -match '^200:[23]\d\d$')
}

function Get-RecoveryReason($Record, $Health, $Endpoint, $Start, $Now) {
    if (!$Health -or $Health.Busy -or !$Endpoint) { return }
    if ($Record.proxy -and $Endpoint -ne $Record.proxy) { return 'proxy-switch' }
    if ($Start -gt $Now.AddMinutes(-3)) { return }
    if ($Health.Dot -eq 'stalled') { return 'executor-stalled' }
    if ($Health.Durable -eq 'failed') { return 'durable-failed' }
}

function Get-ProxyIdle($Package, $Start) {
    $node = Join-Path $Package.InstallLocation 'app\resources\cua_node\bin\node.exe'
    $idle = & $node --no-warnings "$PSScriptRoot\Test-Idle.cjs" ([DateTimeOffset]$Start).ToUnixTimeSeconds()
    return ($LASTEXITCODE -eq 0 -and $idle -eq 'idle')
}

function Invoke-ProxyUpdateRecovery($Package) {
    if ($Package.PackageFamilyName -ne 'OpenAI.Codex_2p2nqsd0c76g0' -or $Package.Status -ne 'Ok') { return }
    if ($env:CODEX_HOME -and $env:CODEX_HOME.TrimEnd('\') -ne (Join-Path $env:USERPROFILE '.codex')) { return }
    $main = @(Get-ProxyDesktopMain $Package)
    $version = $Package.Version.ToString()
    $file = "$PSScriptRoot\proxy-session.json"
    $launcher = "$PSScriptRoot\Start-ChatGPTWithProxy.ps1"
    $prior = if (Test-Path -LiteralPath $file) { Get-Content -Raw -LiteralPath $file | ConvertFrom-Json }
    $now = [datetime]::UtcNow
    if (!$main.Count -and $prior.state -in 'relaunch','exit-pending' -and $prior.version -eq $version) {
        if ((Get-Item -LiteralPath $file).LastWriteTimeUtc -gt $now.AddMinutes(-3)) {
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
    if ($desktop.CommandLine -match '(?:^|\s)--user-data-dir(?:=|\s+)(?:"([^"]+)"|(\S+))') {
        $profileDir = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
        if ($profileDir -ne (Join-Path $env:APPDATA 'Codex\web\Codex')) { return }
    }
    $start = $desktop.CreationDate.ToUniversalTime()
    $key = "$($desktop.ProcessId)-$($start.Ticks)"
    $logs = Join-Path $env:LOCALAPPDATA "Packages\$($Package.PackageFamilyName)\LocalCache\Local\Codex\Logs"
    $settings = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    if ($settings.ProxyEnable -ne 1 -or !$settings.ProxyServer) { return }
    # Use the exact same parsing, TCP, profile and MSIX checks as the launcher.
    try { $endpoint = (& $launcher -Preflight).Proxy } catch { return }
    if (!$endpoint) { return }
    if ($prior.key -ne $key -or $prior.schema -ne 2) {
        $initial = $endpoint
        $launchFile = "$PSScriptRoot\proxy-launch.json"
        if (Test-Path -LiteralPath $launchFile) {
            try {
                $launch = Get-Content -Raw -LiteralPath $launchFile | ConvertFrom-Json
                if ($launch.key -eq $key -and $launch.proxy) { $initial = $launch.proxy }
            } catch { Write-Verbose 'Ignoring incomplete launch record.' }
        }
        $last = [long]$prior.lastAttempt
        # A port switch starts a fresh session. Allow one independent health
        # repair if the new session connects to durable but Dot stalls.
        $locked = ($prior.reason -ne 'proxy-switch' -and
            $prior.state -in 'requested','exit-pending','relaunch','launched','retried' -and
            $prior.target -eq $initial -and $last -gt $now.AddMinutes(-5).Ticks)
        $prior = [pscustomobject]@{ schema=2; key=$key; version=$version; state='watching'; proxy=$initial
            lastAttempt=$last; target=$prior.target; locked=$locked; suspect=''; healthySince=0L; reason='' }
        Save-ProxyRecord $prior
        Write-ProxyEvent "watching pid=$($desktop.ProcessId) version=$version port=$(([uri]$initial).Port)"
    }
    if ($prior.state -in 'requested','exit-pending' -and $prior.lastAttempt -lt $now.AddMinutes(-3).Ticks) {
        $prior.state = 'watching'
        $prior.locked = $true
        Save-ProxyRecord $prior
    }
    if ($prior.state -ne 'watching') { return }
    $health = Get-ProxyHealth $desktop $logs
    if (!$health) { return }
    # A replacement that never gets online must not enter a restart loop.
    if ($prior.locked -and $endpoint -eq $prior.target) {
        if ($health.Dot -eq 'connected' -and $health.Durable -ne 'failed') {
            if (!$prior.healthySince) { $prior.healthySince = $now.Ticks; Save-ProxyRecord $prior }
            if ($prior.healthySince -lt $now.AddMinutes(-3).Ticks) {
                $prior.locked = $false
                Save-ProxyRecord $prior
                Write-ProxyEvent 'executor-stable'
            }
        } elseif ($prior.healthySince) { $prior.healthySince = 0L; Save-ProxyRecord $prior }
        return
    }
    if ($endpoint -ne $prior.proxy -and $prior.suspect -notin 'proxy-switch','route-unavailable') {
        $prior.suspect = 'proxy-switch'
        Save-ProxyRecord $prior
        Write-ProxyEvent "pending reason=proxy-switch port=$(([uri]$endpoint).Port)"
    }
    $reason = Get-RecoveryReason $prior $health $endpoint $start $now
    if ($reason -eq 'durable-failed' -and $prior.suspect -ne $reason) {
        $prior.suspect = $reason
        Save-ProxyRecord $prior
        return
    }
    if (!$reason) {
        if ($prior.suspect -and $endpoint -eq $prior.proxy) { $prior.suspect = ''; Save-ProxyRecord $prior }
        return
    }
    if ($prior.lastAttempt -gt $now.AddMinutes(-2).Ticks) { return }
    if (!(Get-ProxyIdle $Package $start)) { return }
    if (!(Test-ProxyRoute $endpoint)) {
        if ($prior.suspect -ne 'route-unavailable') { Write-ProxyEvent 'route-unavailable; keeping current client' }
        $prior.suspect = 'route-unavailable'
        Save-ProxyRecord $prior
        return
    }
    if (!('ProxyRestartManager' -as [type])) { Add-Type -LiteralPath "$PSScriptRoot\ProxyRestartManager.cs" }
    if ($reason -eq 'proxy-switch') { Start-Sleep -Seconds 4 }
    $process = Get-Process -Id $desktop.ProcessId
    if ($process.Path -ne $desktop.ExecutablePath -or [math]::Abs(($process.StartTime.ToUniversalTime() - $start).TotalMilliseconds) -gt 1) { return }
    if (@(Get-ProxyDesktopMain $Package).Count -ne 1 -or (& $launcher -Preflight).Proxy -ne $endpoint) { return }
    $again = Get-ProxyHealth $desktop $logs
    if ((Get-RecoveryReason $prior $again $endpoint $start ([datetime]::UtcNow)) -ne $reason) { return }
    if (!(Get-ProxyIdle $Package $start) -or $process.HasExited) { return }
    $prior.state = 'requested'
    $prior | Add-Member -NotePropertyName reason -NotePropertyValue $reason -Force
    $prior.lastAttempt = [datetime]::UtcNow.Ticks
    $prior.target = $endpoint
    Save-ProxyRecord $prior
    Write-ProxyEvent "requested reason=$reason port=$(([uri]$endpoint).Port) pid=$($process.Id)"
    $result = [ProxyRestartManager]::RequestGracefulExit($process.Id,$process.StartTime.ToFileTimeUtc())
    if (!$process.WaitForExit(10000)) {
        if ($result -eq 0) { $prior.state = 'exit-pending'; Save-ProxyRecord $prior }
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
