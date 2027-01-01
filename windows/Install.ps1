#requires -Version 5.1
[CmdletBinding(DefaultParameterSetName='Install')]
param(
    [Parameter(ParameterSetName='Check')][switch]$CheckOnly,
    [Parameter(ParameterSetName='Remove')][switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop' -or ![Environment]::Is64BitProcess) {
    throw 'Run this installer with 64-bit Windows PowerShell (powershell.exe).'
}
$root = Join-Path $env:LOCALAPPDATA 'CodexDotRepair'
$taskName = 'CodexDotRepair-ExecutorPlugin'
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$hostExe = Join-Path $env:SystemRoot 'System32\wscript.exe'
$arguments = '//B //NoLogo "' + (Join-Path $root 'RunHidden.vbs') + '" '
$files = @('RunHidden.vbs','Start-ChatGPTWithProxy.ps1','Sync-ExecutorPlugin.ps1',
           'UpdateProxy.ps1','Test-Idle.cjs','ProxyRestartManager.cs')
# Keep this script ASCII so that Windows PowerShell can read a GitHub ZIP.
$linkName = 'ChatGPT' + (-join [char[]](0xff08,0x7cfb,0x7edf,0x4ee3,0x7406,0xff09)) + '.lnk'
$shell = New-Object -ComObject WScript.Shell
$links = foreach ($folder in 'DesktopDirectory','Programs') {
    $path = Join-Path ([Environment]::GetFolderPath($folder)) $linkName
    $link = $shell.CreateShortcut($path)
    if ((Test-Path -LiteralPath $path) -and ($link.TargetPath -ne $hostExe -or $link.Arguments -ne ($arguments + 'launch'))) {
        throw "Unrelated shortcut found. Resolve the name conflict first: $path"
    }
    [pscustomobject]@{ Path = $path; Link = $link }
}
$existing = Get-ScheduledTask -TaskPath '\' | Where-Object TaskName -eq $taskName
if ($existing -and (@($existing.Actions).Count -ne 1 -or $existing.Actions[0].Execute -ne $hostExe -or
    $existing.Actions[0].Arguments -ne ($arguments + 'sync') -or $existing.Principal.RunLevel -ne 'Limited')) {
    throw "Unrelated task found. Resolve the name conflict first: $taskName"
}
if ($Uninstall) {
    if ($existing) { Unregister-ScheduledTask -TaskPath '\' -TaskName $taskName -Confirm:$false }
    foreach ($entry in $links) {
        if (Test-Path -LiteralPath $entry.Path) { Remove-Item -LiteralPath $entry.Path }
    }
    Write-Host "Removed task and shortcuts. Kept config, plugin copies and files in $root."
    return
}

# Only edit an unambiguous, ordinary [features] table. Preserve unknown settings.
function Get-ProxyConfig([string]$Text) {
    $newline = if ($Text.Contains([Environment]::NewLine)) { [Environment]::NewLine } else { [string][char]10 }
    $section = [regex]::Matches($Text, '(?m)^[ \t]*\[[ \t]*features[ \t]*\][ \t]*(?:#[^\r\n]*)?(?=\r?$)')
    $key = [regex]::Matches($Text, '(?m)^[ \t]*respect_system_proxy[ \t]*=[ \t]*(true|false)(?=[ \t]*(?:#[^\r\n]*)?\r?$)')
    $manual = 'Use a single [features] table with respect_system_proxy = true in config.toml. See README.md.'
    if ($section.Count -gt 1 -or $key.Count -gt 1) { throw $manual }
    if ($key.Count) {
        if (!$section.Count -or $key[0].Index -le $section[0].Index) { throw $manual }
        $between = $Text.Substring($section[0].Index + $section[0].Length, $key[0].Index - $section[0].Index - $section[0].Length)
        if ($between -match '(?m)^[ \t]*\[') { throw $manual }
        if ($key[0].Groups[1].Value -eq 'true') { return $Text }
    }
    if ($Text.Contains('"""') -or $Text.Contains("'''") -or
        $Text -match '(?m)^[ \t]*(?:["'']?features["'']?\s*[.=]|\[+\s*["'']features["'']|["'']respect_system_proxy["''])') {
        throw $manual
    }
    if ($key.Count) { return $Text.Remove($key[0].Groups[1].Index,5).Insert($key[0].Groups[1].Index,'true') }
    $line = 'respect_system_proxy = true'
    if ($section.Count) { return $Text.Insert($section[0].Index + $section[0].Length, $newline + $line) }
    return $Text + $(if ($Text.Length) { $newline + $newline }) + '[features]' + $newline + $line + $newline
}

if ($env:CODEX_HOME -and $env:CODEX_HOME.TrimEnd('\') -ne (Join-Path $env:USERPROFILE '.codex')) {
    throw 'Custom CODEX_HOME is not supported by this version.'
}
foreach ($name in $files) {
    $source = Join-Path $PSScriptRoot $name
    if (!(Test-Path -LiteralPath $source -PathType Leaf)) { throw "Missing file: $name. Extract the entire ZIP." }
    if (Get-Item -LiteralPath $source -Stream Zone.Identifier -ErrorAction SilentlyContinue) {
        throw "Review the files, unblock the downloaded ZIP and extract again: $name"
    }
}
& "$env:SystemRoot\System32\cscript.exe" //B //NoLogo (Join-Path $PSScriptRoot 'RunHidden.vbs')
if ($LASTEXITCODE -ne 2 -or !(Test-Path -LiteralPath $hostExe)) { throw 'Windows Script Host / VBScript unavailable.' }
$check = & "$PSScriptRoot\Start-ChatGPTWithProxy.ps1" -Preflight
Write-Host "Desktop $($check.Version), profile and local proxy port OK."
$pkg = Get-AppxPackage -Name OpenAI.Codex | Where-Object {
    $_.PackageFamilyName -eq 'OpenAI.Codex_2p2nqsd0c76g0' -and $_.Status -eq 'Ok'
} | Sort-Object Version -Descending | Select-Object -First 1
$node = Join-Path $pkg.InstallLocation 'app\resources\cua_node\bin\node.exe'
$state = & $node --no-warnings "$PSScriptRoot\Test-Idle.cjs" 1
if ($LASTEXITCODE -ne 0 -or $state -notin 'busy','idle') { throw 'Cannot check Codex thread history. Open a local conversation first.' }
if (!('ProxyRestartManager' -as [type])) { Add-Type -LiteralPath "$PSScriptRoot\ProxyRestartManager.cs" }
$config = Join-Path $env:USERPROFILE '.codex\config.toml'
$utf8 = New-Object Text.UTF8Encoding($false,$true)
$old = if ([IO.File]::Exists($config)) { [IO.File]::ReadAllText($config,$utf8) } else { '' }
$new = Get-ProxyConfig $old
if ($old -cne $new) { Write-Host 'Will enable respect_system_proxy in the user config.' }
$action = New-ScheduledTaskAction -Execute $hostExe -Argument ($arguments + 'sync')
$triggers = @(
    New-ScheduledTaskTrigger -AtLogOn -User $user
    New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
)
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
# A cold PowerShell start can outlast one interval. Never overlap two runs.
$settings = New-ScheduledTaskSettingsSet -Hidden -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 3)
if ($CheckOnly) {
    Write-Host 'Preflight OK. No installation changes made.'
    return
}

[void][IO.Directory]::CreateDirectory($root)
foreach ($name in $files) {
    $from = Join-Path $PSScriptRoot $name
    $to = Join-Path $root $name
    if ($from -ne $to) { Copy-Item -LiteralPath $from -Destination $to -Force }
    if ((Get-FileHash -LiteralPath $from).Hash -ne (Get-FileHash -LiteralPath $to).Hash) { throw "Copy failed: $name" }
}
if ($old -cne $new) {
    $temp = "$config.$PID.tmp"
    try {
        [IO.File]::WriteAllText($temp,$new,$utf8)
        if ([IO.File]::Exists($config)) {
            if ([IO.File]::ReadAllText($config,$utf8) -cne $old) { throw 'Config changed during installation. Retry.' }
            $backup = "$config.dot-$(Get-Date -Format yyyyMMdd-HHmmss-fff).bak"
            [IO.File]::Replace($temp,$config,$backup)
            Write-Host "Config backup: $backup"
        } else { [IO.File]::Move($temp,$config) }
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}
$iconSource = Join-Path $pkg.InstallLocation 'app\resources\chatgpt-app-light.ico'
$icon = Join-Path $root 'chatgpt-app-light.ico'
if (Test-Path -LiteralPath $iconSource) { Copy-Item -LiteralPath $iconSource -Destination $icon -Force }
else { $icon = Join-Path $pkg.InstallLocation 'app\ChatGPT.exe' }
foreach ($entry in $links) {
    $entry.Link.TargetPath = $hostExe
    $entry.Link.Arguments = $arguments + 'launch'
    $entry.Link.IconLocation = "$icon,0"
    $entry.Link.WorkingDirectory = $root
    $entry.Link.Save()
}
Register-ScheduledTask -TaskPath '\' -TaskName $taskName -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force | Out-Null
Write-Host "Installed in $root. The first scheduled check runs in about one minute."
Write-Host 'For a first installation, open ChatGPT from the proxy shortcut when idle. Upgrades take effect on the next check.'
