# Offline regression checks. No client control, network or registry writes.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\UpdateProxy.ps1"
$now = [DateTime]::UtcNow
$root = Join-Path ([IO.Path]::GetTempPath()) ('dot-log-test-' + [guid]::NewGuid().ToString('N'))
$dir = Join-Path $root ($now.ToString('yyyy/MM/dd',[Globalization.CultureInfo]::InvariantCulture))
$desktop = [pscustomobject]@{ ProcessId=7123; CreationDate=$now.AddMinutes(-10) }
$path = Join-Path $dir ('codex-desktop-' + [guid]::NewGuid() + '-7123-t0-i1.log')
function Add-Event([int]$Seconds, [string]$Message) {
    $stamp = $now.AddSeconds(-$Seconds).ToString('o')
    [IO.File]::AppendAllText($path,"$stamp info $Message" + [Environment]::NewLine)
}
function Assert-Case([string]$Name, [string]$Expected, [string]$Endpoint='proxy-a') {
    $h = Get-ProxyHealth $desktop $root $now
    if (!$h) { throw 'No fixture data' }
    $why = Get-RecoveryReason @{proxy='proxy-a'} $h $Endpoint $desktop.CreationDate $now
    if ("$why" -ne "$Expected") { throw "$Name expected '$Expected', got '$why' ($h)" }
    Write-Host "PASS $Name"
}
try {
    [void][IO.Directory]::CreateDirectory($dir)
    $sample = '[tpp-local-executor] Local Work executor connection observation connectedMs=0 episodeSequence=1 event=sample phase=initial'
    $ok = '[AppServerConnection] hostId=durable initialized=true next=connected'
    Add-Event 260 $ok
    Add-Event 94 "$sample openAgeMs=120000"
    Assert-Case 'single zero sample' ''
    Add-Event 34 "$sample openAgeMs=180000"
    Assert-Case 'executor stalled despite healthy desktop' 'executor-stalled'
    Add-Event 33 '[tpp-local-executor] Local Work executor connected to rendezvous'
    Assert-Case 'executor recovered' ''
    Assert-Case 'proxy changed' 'proxy-switch' 'proxy-b'
    Add-Event 9 'method=thread/resume'
    Assert-Case 'recent activity' '' 'proxy-b'
    [IO.File]::WriteAllText($path,'')
    $ws = '[AppServerConnection] app_server_connection.websocket_error'
    Add-Event 80 "$ws connectionId=2 hostKind=durable"
    Add-Event 20 "$ws connectionId=3 hostKind=durable"
    Assert-Case 'brief outage' ''
    Add-Event 190 "$ws connectionId=1 hostKind=durable"
    Assert-Case 'sustained outage' 'durable-failed'
    Add-Event 5 $ok
    Assert-Case 'successful reconnect' ''
    [IO.File]::WriteAllText($path,'')
    Add-Event 202 "$sample openAgeMs=180000"
    Add-Event 142 "$sample openAgeMs=240000"
    Assert-Case 'stale samples' ''
    Add-Event 82 "$sample openAgeMs=300000"
    Add-Event 80 '[tpp-local-executor] Local Work executor connection observation event=episode_finished outcome=cancelled'
    Assert-Case 'cancelled startup' ''
} finally {
    if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    # Only remove the four empty test directories, never a tree.
    for ($i=0; $i -lt 4; $i++) {
        if ([IO.Directory]::Exists($dir)) { [IO.Directory]::Delete($dir) }
        $dir = [IO.Path]::GetDirectoryName($dir)
    }
}
