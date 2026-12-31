[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$package = Get-AppxPackage -Name OpenAI.Codex | Where-Object {
    $_.PackageFamilyName -eq 'OpenAI.Codex_2p2nqsd0c76g0' -and $_.Status -eq 'Ok'
} | Sort-Object Version -Descending | Select-Object -First 1
if (-not $package) { return }

$packagePlugin = Join-Path $package.InstallLocation 'app\resources\plugins\openai-bundled\plugins\codex-app-tools'
$privateWeb = Join-Path $env:LOCALAPPDATA "Packages\$($package.PackageFamilyName)\LocalCache\Roaming\Codex\web"
$roamingWeb = Join-Path $env:APPDATA 'Codex\web'
$relativeFiles = @('.codex-plugin\plugin.json', 'scripts\launch_codex_app_tools_mcp', 'scripts\launch_codex_app_tools_mcp.cmd', 'server.mjs', '.mcp.json')
$logPath = Join-Path $PSScriptRoot 'repair.log'

try {
    . "$PSScriptRoot\UpdateProxy.ps1"
    Invoke-ProxyUpdateRecovery $package
} catch {
    $failure = $_.Exception.GetType().Name
    $location = $_.InvocationInfo.ScriptLineNumber
    Add-Content -LiteralPath $logPath -Encoding UTF8 -ErrorAction SilentlyContinue -Value (
        "{0:o} proxy-recovery error={1} line={2}" -f [DateTimeOffset]::Now,$failure,$location)
}

if (-not (Test-Path -LiteralPath $privateWeb -PathType Container)) { return }

function Get-Digest([string]$Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Update-File([string]$From, [string]$To, [string]$Digest) {
    if ([IO.File]::Exists($To) -and (Get-Digest $To) -eq $Digest) { return $false }
    $directory = [IO.Path]::GetDirectoryName($To)
    [void][IO.Directory]::CreateDirectory($directory)
    $temporary = Join-Path $directory ('.dot-repair-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::Copy($From, $temporary)
        if ((Get-Digest $temporary) -ne $Digest) { throw "Source changed during copy: $From" }
        if ([IO.File]::Exists($To)) {
            [IO.File]::Replace($temporary, $To, [System.Management.Automation.Language.NullString]::Value)
        } else {
            [IO.File]::Move($temporary, $To)
        }
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
    return $true
}

$profiles = Get-ChildItem -LiteralPath $privateWeb -Directory
foreach ($profileDirectory in $profiles) {
    $privatePlugin = Join-Path $profileDirectory.FullName 'executor-plugins\codex-app-tools'
    $manifestFile = Join-Path $privatePlugin '.mcp.json'
    if (-not [IO.File]::Exists($manifestFile)) { continue }
    $manifest = Get-Content -LiteralPath $manifestFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $destination = Join-Path $roamingWeb "$($profileDirectory.Name)\executor-plugins\codex-app-tools"
    if ($manifest.mcpServers.codex_app.cwd -ne $destination) { continue }

    # Verify the executable files against this user's registered MSIX version.
    # The executor generates .mcp.json for its own profile.
    $digests = @{}
    $matchesPackage = $true
    foreach ($relative in $relativeFiles) {
        $source = Join-Path $privatePlugin $relative
        if (-not [IO.File]::Exists($source)) { $matchesPackage = $false; break }
        $digests[$relative] = Get-Digest $source
        if ($relative -ne '.mcp.json') {
            $original = Join-Path $packagePlugin $relative
            if (-not [IO.File]::Exists($original) -or (Get-Digest $original) -ne $digests[$relative]) {
                $matchesPackage = $false
                break
            }
        }
    }
    if (-not $matchesPackage) { continue }

    $changed = @(
        foreach ($relative in $relativeFiles) {
            if (Update-File (Join-Path $privatePlugin $relative) (Join-Path $destination $relative) $digests[$relative]) {
                $relative
            }
        }
    )
    if ($changed.Count) {
        $entry = '{0:o} MSIX={1} profile={2} synchronized={3}' -f (Get-Date), $package.Version, $profileDirectory.Name, ($changed -join ',')
        Add-Content -LiteralPath $logPath -Value $entry -Encoding UTF8
        Write-Output $entry
    }
}
