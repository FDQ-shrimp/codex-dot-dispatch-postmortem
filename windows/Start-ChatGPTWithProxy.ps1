[CmdletBinding()]
param([switch]$Preflight, [switch]$ShowErrors)

$ErrorActionPreference = 'Stop'

function Get-LocalProxyUri([string]$ProxySetting) {
    $parts = @($ProxySetting.Split(';') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $entry = $parts | Where-Object { $_ -match '^https\s*=' } | Select-Object -First 1
    if (-not $entry) { $entry = $parts | Where-Object { $_ -match '^http\s*=' } | Select-Object -First 1 }
    if (-not $entry) { $entry = $parts | Where-Object { $_ -notmatch '=' } | Select-Object -First 1 }
    if (-not $entry) { throw 'Windows has no HTTP proxy endpoint for ChatGPT.' }

    $address = ($entry -replace '^https?\s*=\s*', '').Trim()
    if ($address -notmatch '^https?://') { $address = "http://$address" }
    $uri = [uri]$address
    if (-not $uri.IsLoopback -or $uri.Scheme -notin 'http','https' -or $uri.UserInfo -or $uri.AbsolutePath -ne '/' -or $uri.Query -or $uri.Fragment) {
        throw 'The configured Windows proxy must be a local HTTP proxy without credentials.'
    }
    $client = New-Object Net.Sockets.TcpClient
    try {
        $probe = $client.ConnectAsync($uri.DnsSafeHost, $uri.Port)
        if (-not $probe.Wait(2000)) { throw 'The local proxy port did not answer within two seconds.' }
    } finally { $client.Dispose() }
    return $uri.GetLeftPart([UriPartial]::Authority)
}

try {
    $pkg = Get-AppxPackage -Name OpenAI.Codex |
        Where-Object { $_.PackageFamilyName -eq 'OpenAI.Codex_2p2nqsd0c76g0' -and $_.Status -eq 'Ok' } |
        Sort-Object Version -Descending | Select-Object -First 1
    if (-not $pkg) { throw 'The registered ChatGPT desktop package could not be found.' }
    $manifest = Get-AppxPackageManifest -Package $pkg.PackageFullName
    $app = $manifest.Package.Applications.Application | Where-Object {
        $_.SelectSingleNode(".//*[local-name()='ExecutionAlias' and @Alias='chatgpt-desktop.exe']")
    } | Select-Object -First 1
    if (-not $app) { throw 'The installed ChatGPT package does not declare its desktop launch alias.' }
    $aliasPath = Join-Path $env:LOCALAPPDATA ('Microsoft\WindowsApps\' + $pkg.PackageFamilyName + '\chatgpt-desktop.exe')
    if (Test-Path -LiteralPath $aliasPath -PathType Leaf) {
        $launchPath = $aliasPath
    } else {
        $launchPath = Join-Path $pkg.InstallLocation $app.Executable
        $signature = Get-AuthenticodeSignature -LiteralPath $launchPath
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '(?i)OpenAI') {
            throw 'The registered ChatGPT executable has no valid OpenAI signature.'
        }
    }

    $settings = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    if ($settings.ProxyEnable -ne 1 -or -not $settings.ProxyServer) {
        throw 'Enable the local Windows system proxy before starting ChatGPT with this shortcut.'
    }
    $proxyUri = Get-LocalProxyUri $settings.ProxyServer
    $profilePath = Join-Path $env:APPDATA 'Codex\web\Codex'
    $privateProfile = Join-Path $env:LOCALAPPDATA ('Packages\' + $pkg.PackageFamilyName + '\LocalCache\Roaming\Codex\web\Codex')
    if (!(Test-Path -LiteralPath (Join-Path $privateProfile 'Local State') -PathType Leaf) -or
        !(Test-Path -LiteralPath (Join-Path $privateProfile '.codex-tpp-local-executor-installation-id') -PathType Leaf)) {
        throw 'The existing Codex profile or its local executor registration was not found.'
    }
    $bypass = @($env:NO_PROXY -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $bypass = @(($bypass + @('localhost','127.0.0.1','::1','[::1]')) | Select-Object -Unique)
    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = $launchPath
    $start.Arguments = '--user-data-dir="' + $profilePath + '"'
    $start.EnvironmentVariables['CODEX_ELECTRON_USER_DATA_PATH'] = $profilePath
    $start.UseShellExecute = $false
    $start.WorkingDirectory = $env:USERPROFILE
    $start.EnvironmentVariables['NODE_USE_ENV_PROXY'] = '1'
    $start.EnvironmentVariables['HTTP_PROXY'] = $proxyUri
    $start.EnvironmentVariables['HTTPS_PROXY'] = $proxyUri
    $start.EnvironmentVariables['NO_PROXY'] = $bypass -join ','

    if ($Preflight) {
        return [pscustomobject]@{
            Version = $pkg.Version.ToString()
            LaunchPath = $start.FileName
            ExpectedProfile = $profilePath
            Proxy = $proxyUri
            NodeUseEnvProxy = $start.EnvironmentVariables['NODE_USE_ENV_PROXY']
            LoopbackBypass = ($bypass -contains 'localhost' -and $bypass -contains '127.0.0.1' -and $bypass -contains '::1')
        }
    }

    $process = [Diagnostics.Process]::Start($start)
    # A switch may happen before the first scheduled poll. Only trust a
    # launch record if both the PID and creation time match the live client.
    try {
        $ticks = $process.StartTime.ToUniversalTime().Ticks
        # Win32_Process reports microseconds, DateTime reports 100 ns ticks.
        $record = @{ key = "$($process.Id)-$($ticks - ($ticks % 10))"; proxy = $proxyUri }
        [IO.File]::WriteAllText("$PSScriptRoot\proxy-launch.json", ($record | ConvertTo-Json -Compress))
    } catch { Write-Verbose 'Launch metadata unavailable. The monitor will use its first observation.' }
    finally { $process.Dispose() }
} catch {
    if ($ShowErrors) {
        Add-Type -AssemblyName System.Windows.Forms
        [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'ChatGPT proxy launcher')
    }
    throw
}
