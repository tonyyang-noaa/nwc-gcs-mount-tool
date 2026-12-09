<#
.SYNOPSIS
    GCS Bucket Mounting Tool
.VERSION
    2.1.0
.DESCRIPTION
    A lightweight WPF tool to manage and auto-mount multiple GCS buckets.
    - FETCH FIX: Intercepts blank Project IDs during Fetch and prompts the user, preventing GCS API rejection errors.
    - AUTH FIX: Direct execution of rclone via Start-Process ensures browser launch.
    - PORT FIX: 'Zombie Killer' terminates stuck rclone processes holding port 53682.
    - PERSISTENCE: Auto-resumes auth state on boot so users only log in once.
    - PERFORMANCE: Adds configurable rclone concurrency, buffering, read-ahead, and chunked read tuning.
    - DELETE CLEANUP: Prunes empty Cloud Console folder records after mounted-drive file and folder deletes.
    - UI FIX: Updated button texts to "New" and "Delete", and heading to "Connection Settings". Removed (Gold) from title.
    - VALIDATION: Strict gatekeeper checks bucket access before attempting to mount.
    - ENCODING FIX: Compiler-safe strings (no emojis).
#>
param (
    [switch]$AutoMount
)

# --- 1. Load Assemblies ---
Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing 

# --- 2. Silent Process Wrapper (Prevents .EXE Compiler Popups) ---
function Invoke-SilentProcess {
    param([string]$ExePath, [string]$ArgList)
    
    $tOut = [System.IO.Path]::GetTempFileName()
    $tErr = [System.IO.Path]::GetTempFileName()
    
    $proc = Start-Process -FilePath $ExePath -ArgumentList $ArgList -WindowStyle Hidden -Wait -PassThru -RedirectStandardOutput $tOut -RedirectStandardError $tErr
    
    Start-Sleep -Milliseconds 100
    
    $outText = Get-Content $tOut -Raw -ErrorAction SilentlyContinue
    $errText = Get-Content $tErr -Raw -ErrorAction SilentlyContinue
    
    Remove-Item $tOut, $tErr -Force -ErrorAction SilentlyContinue
    
    return [PSCustomObject]@{ ExitCode = $proc.ExitCode; Output = $outText; Error = $errText }
}

# --- 3. Configuration Management ---
$configPath = "$env:APPDATA\GCSMountApp"
$configFile = "$configPath\settings_multi.json"
$global:logPath = "$configPath\rclone.log"
$startupFolder = [Environment]::GetFolderPath('Startup')
$shortcutPath = "$startupFolder\GCSMultiMount.lnk"
$global:IsAuthenticated = $false
$global:FolderDeleteWatchers = @{}
$global:ConsoleRootReconcileIntervalMs = 15000

if (-not (Test-Path $configPath)) { New-Item -ItemType Directory -Path $configPath | Out-Null }

function Get-DefaultGlobalConfig {
    return [ordered]@{
        RclonePath = ""
        WinFspPath = ""
        CacheDir = "C:\RcloneCache"
        CacheMaxSize = "20"
        CacheMaxAge = "1"
        TransferCount = "8"
        CheckerCount = "16"
        BufferSizeMb = "64"
        ReadAheadMb = "256"
        MultiThreadStreams = "8"
        ChunkSizeMb = "64"
        DirCacheTimeMin = "5"
        AttrTimeoutSec = "10"
        FastFingerprint = "True"
        NoChecksum = "False"
        NoModtime = "False"
        DisableHttp2 = "False"
        NetworkMode = "False"
        OAuthClientId = ""
        OAuthClientSecret = ""
    }
}

function Protect-OAuthSecret([string]$PlainText) {
    if ([string]::IsNullOrWhiteSpace($PlainText)) { return "" }
    try {
        $sec = ConvertTo-SecureString -String $PlainText -AsPlainText -Force
        return "dpapi:" + (ConvertFrom-SecureString -SecureString $sec)
    } catch {
        return $PlainText
    }
}

function Unprotect-OAuthSecret([string]$StoredValue) {
    if ([string]::IsNullOrWhiteSpace($StoredValue)) { return "" }
    if ($StoredValue.StartsWith("dpapi:")) {
        $bstr = [IntPtr]::Zero
        try {
            $sec = ConvertTo-SecureString -String $StoredValue.Substring(6)
            $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
            return [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
        } catch {
            return ""
        } finally {
            if ($bstr -ne [IntPtr]::Zero) { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
        }
    }
    return $StoredValue
}

function New-DefaultAppConfig {
    $globalDefaults = Get-DefaultGlobalConfig
    return [PSCustomObject]@{ Global = [PSCustomObject]$globalDefaults; Mounts = @() }
}

function Set-ConfigDefaults($Config) {
    if (-not $Config) { return New-DefaultAppConfig }

    $globalDefaults = Get-DefaultGlobalConfig
    if ($null -eq $Config.Global) {
        $Config | Add-Member -NotePropertyName Global -NotePropertyValue ([PSCustomObject]$globalDefaults) -Force
    }

    foreach ($key in $globalDefaults.Keys) {
        if ($null -eq $Config.Global.PSObject.Properties[$key]) {
            $Config.Global | Add-Member -NotePropertyName $key -NotePropertyValue $globalDefaults[$key]
        } elseif ([string]::IsNullOrWhiteSpace([string]$Config.Global.$key) -and -not [string]::IsNullOrWhiteSpace([string]$globalDefaults[$key])) {
            $Config.Global.$key = $globalDefaults[$key]
        }
    }

    if ($null -eq $Config.Mounts) { $Config | Add-Member -NotePropertyName Mounts -NotePropertyValue @() -Force }
    $Config.Mounts = @($Config.Mounts)
    return $Config
}

function Get-GlobalConfigValue($Name) {
    $globalDefaults = Get-DefaultGlobalConfig
    $value = $global:appConfig.Global.$Name
    if ([string]::IsNullOrWhiteSpace([string]$value)) { return [string]$globalDefaults[$Name] }
    return [string]$value
}

function Set-GlobalConfigValue($Name, $Value) {
    if ($null -eq $global:appConfig.Global.PSObject.Properties[$Name]) {
        $global:appConfig.Global | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    } else {
        $global:appConfig.Global.$Name = $Value
    }
}

function Convert-ToPositiveIntegerText {
    param(
        [object]$Value,
        [string]$Default,
        [int]$Minimum = 1,
        [int]$Maximum = 1024
    )

    $text = ([string]$Value).Trim()
    [int]$parsed = 0
    if ([int]::TryParse($text, [ref]$parsed) -and $parsed -ge $Minimum) {
        if ($parsed -gt $Maximum) { $parsed = $Maximum }
        return [string]$parsed
    }

    return $Default
}

function Convert-ToBoolText {
    param(
        [object]$Value,
        [string]$Default = "False"
    )

    $text = ([string]$Value).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return $Default }
    if ($text -match '^(?i:true|1|yes|on)$') { return "True" }
    if ($text -match '^(?i:false|0|no|off)$') { return "False" }
    return $Default
}

function Import-Config {
    if (Test-Path $configFile) {
        try {
            $json = Get-Content $configFile -Raw | ConvertFrom-Json
            if ($null -eq $json.Mounts) { return New-DefaultAppConfig }
            return Set-ConfigDefaults $json
        } catch { }
    }
    return New-DefaultAppConfig
}

function Save-Config {
    $global:appConfig | ConvertTo-Json -Depth 4 | Set-Content $configFile
}

$global:appConfig = Import-Config
$global:CurrentEditId = "NEW"

# --- 4. Core System Functions ---
function Get-MountLogPath($DriveLetter) {
    if ([string]::IsNullOrWhiteSpace($DriveLetter)) { return $global:logPath }
    $letter = $DriveLetter.Trim().TrimEnd(':').ToUpperInvariant()
    return "$configPath\rclone_$letter.log"
}

$global:CachedRcloneExe = $null
$global:CachedRclonePathKey = $null
$global:CachedGcloudExe = $null
$global:GcloudExeChecked = $false

function Reset-CachedExePaths {
    $global:CachedRcloneExe = $null
    $global:CachedRclonePathKey = $null
    $global:CachedGcloudExe = $null
    $global:GcloudExeChecked = $false
}

function Get-RcloneExe {
    $rExe = if ($global:appConfig -and $global:appConfig.Global) { [string]$global:appConfig.Global.RclonePath } else { "" }
    if ($global:CachedRcloneExe -and $global:CachedRclonePathKey -eq $rExe -and (Test-Path $global:CachedRcloneExe)) {
        return $global:CachedRcloneExe
    }

    if ($rExe -and (Test-Path "$rExe\rclone.exe")) {
        $global:CachedRcloneExe = "$rExe\rclone.exe"
        $global:CachedRclonePathKey = $rExe
        return $global:CachedRcloneExe
    }

    $rCmdObj = Get-Command "rclone.exe" -ErrorAction SilentlyContinue
    if (-not $rCmdObj) {
        $envPath = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")
        if ($rExe) { $envPath += ";$rExe" }
        $env:Path = $envPath
        $rCmdObj = Get-Command "rclone.exe" -ErrorAction SilentlyContinue
    }

    $rCmd = if ($rCmdObj) { $rCmdObj.Source } elseif ($rExe -and (Test-Path "$rExe\rclone.exe")) { "$rExe\rclone.exe" } else { $null }
    $global:CachedRcloneExe = $rCmd
    $global:CachedRclonePathKey = $rExe
    return $rCmd
}

function Get-ActiveMountPidMap {
    $map = @{}
    if (-not (Get-Process -Name "rclone" -ErrorAction SilentlyContinue)) { return $map }

    $procs = Get-CimInstance Win32_Process -Filter "Name='rclone.exe'" -ErrorAction SilentlyContinue
    if ($procs) {
        foreach ($p in $procs) {
            if ($p.CommandLine -match "(?i)\s([A-Z]:)\s") {
                $map[$Matches[1].ToUpperInvariant()] = $p.ProcessId
            }
        }
    }
    return $map
}

function Get-MountPID($DriveLetter, $PidMap = $null) {
    if ([string]::IsNullOrWhiteSpace($DriveLetter)) { return $null }
    $key = $DriveLetter.Trim().ToUpperInvariant()
    if (-not $key.EndsWith(":")) { $key += ":" }

    $map = if ($null -ne $PidMap) { $PidMap } else { Get-ActiveMountPidMap }
    if ($map.ContainsKey($key)) { return $map[$key] }
    return $null
}

function Get-RcloneRcPort($DriveLetter) {
    if ([string]::IsNullOrWhiteSpace($DriveLetter)) { return 5572 }
    $letter = $DriveLetter.Trim().TrimEnd(':').ToUpperInvariant()
    if ($letter.Length -ne 1) { return 5572 }
    return 5572 + ([int][char]$letter - [int][char]'A')
}

function Get-GcloudExe {
    if ($global:GcloudExeChecked) { return $global:CachedGcloudExe }
    $global:GcloudExeChecked = $true

    $gCmd = Get-Command "gcloud.cmd" -ErrorAction SilentlyContinue
    if ($gCmd) { $global:CachedGcloudExe = $gCmd.Source; return $global:CachedGcloudExe }

    $gPs = Get-Command "gcloud.ps1" -ErrorAction SilentlyContinue
    if ($gPs) { $global:CachedGcloudExe = $gPs.Source; return $global:CachedGcloudExe }

    $global:CachedGcloudExe = $null
    return $null
}

function ConvertTo-GcsFolderPath($PathText) {
    if ([string]::IsNullOrWhiteSpace($PathText)) { return "" }

    $path = $PathText.Trim().Replace('\', '/')
    $path = $path -replace '^gs://[^/]+/', ''
    $path = $path.Trim('/')

    if ([string]::IsNullOrWhiteSpace($path)) { return "" }
    return "$path/"
}

function Get-GcsParentFolderPath($PathText) {
    if ([string]::IsNullOrWhiteSpace($PathText)) { return "" }

    $path = $PathText.Trim().Replace('\', '/')
    $path = $path -replace '^gs://[^/]+/', ''
    $path = $path.Trim('/')
    if ([string]::IsNullOrWhiteSpace($path)) { return "" }

    $lastSlash = $path.LastIndexOf('/')
    if ($lastSlash -lt 0) { return "" }

    return ConvertTo-GcsFolderPath $path.Substring(0, $lastSlash)
}

function Get-GcsCompatibilityArgs {
    return "--gcs-bucket-policy-only --gcs-directory-markers --gcs-object-acl="
}

function Stop-ConsoleFolderDeleteWatcher($DriveLetter) {
    if ([string]::IsNullOrWhiteSpace($DriveLetter)) { return }
    $key = $DriveLetter.Trim().ToUpperInvariant()
    if (-not $global:FolderDeleteWatchers.ContainsKey($key)) { return }

    $entry = $global:FolderDeleteWatchers[$key]
    try {
        foreach ($subscription in @($entry.Subscription, $entry.DriveSubscription, $entry.LogSubscription, $entry.RootReconcileSubscription)) {
            if ($subscription) {
                Unregister-Event -SubscriptionId $subscription.Id -ErrorAction SilentlyContinue
                Remove-Job -Id $subscription.Id -Force -ErrorAction SilentlyContinue
            }
        }
    } catch { }

    try {
        foreach ($watcher in @($entry.Watcher, $entry.DriveWatcher, $entry.LogWatcher, $entry.RootReconcileTimer)) {
            if ($watcher) {
                if ($watcher -is [System.Windows.Threading.DispatcherTimer]) {
                    $watcher.Stop()
                } elseif ($watcher -is [System.Threading.Timer]) {
                    $watcher.Dispose()
                } elseif ($watcher -is [System.Timers.Timer]) {
                    $watcher.Stop()
                    $watcher.Dispose()
                } else {
                    $watcher.EnableRaisingEvents = $false
                    $watcher.Dispose()
                }
            }
        }
    } catch { }

    try {
        if ($entry.RootReconcileProcess -and -not $entry.RootReconcileProcess.HasExited) {
            Stop-Process -Id $entry.RootReconcileProcess.Id -Force -ErrorAction SilentlyContinue
        }
    } catch { }

    $global:FolderDeleteWatchers.Remove($key)
}

function Stop-AllConsoleFolderDeleteWatchers {
    foreach ($key in @($global:FolderDeleteWatchers.Keys)) {
        Stop-ConsoleFolderDeleteWatcher $key
    }
}

function Initialize-ConsoleFolderCleanupWorker {
    $workerPath = Join-Path $configPath "console_folder_cleanup_worker.ps1"
    $workerScript = @'
param(
    [Parameter(Mandatory=$true)][ValidateSet("Folder","File","ReconcileRoot")][string]$Mode,
    [Parameter(Mandatory=$true)][string]$GcloudPath,
    [Parameter(Mandatory=$true)][string]$BucketName,
    [string]$ProjectId = "",
    [Parameter(Mandatory=$true)][string]$LogPath,
    [string]$RelativePath = "",
    [string]$DriveRoot = ""
)

function Write-CleanupLog($Level, $Message) {
    Add-Content -Path $LogPath -Value "$(Get-Date -Format 'yyyy/MM/dd HH:mm:ss') $Level : $Message" -ErrorAction SilentlyContinue
}

function ConvertTo-GcsFolderPath($PathText) {
    if ([string]::IsNullOrWhiteSpace($PathText)) { return "" }
    $path = $PathText.Trim().Replace('\', '/')
    $path = $path -replace '^gs://[^/]+/', ''
    $path = $path.Trim('/')
    if ([string]::IsNullOrWhiteSpace($path)) { return "" }
    return "$path/"
}

function Get-GcsParentFolderPath($PathText) {
    if ([string]::IsNullOrWhiteSpace($PathText)) { return "" }
    $path = $PathText.Trim().Replace('\', '/')
    $path = $path -replace '^gs://[^/]+/', ''
    $path = $path.Trim('/')
    if ([string]::IsNullOrWhiteSpace($path)) { return "" }
    $lastSlash = $path.LastIndexOf('/')
    if ($lastSlash -lt 0) { return "" }
    return ConvertTo-GcsFolderPath $path.Substring(0, $lastSlash)
}

function Invoke-GcloudStorageCommandWithRetry {
    param(
        [string]$StepName,
        [string]$CommandArgs,
        [bool]$LogFailure = $true
    )

    $notFoundPattern = "(?i)(not found|matched no|no urls matched|does not exist|404)"
    $combinedText = ""

    foreach ($attempt in 1..3) {
        $tmpOut = [System.IO.Path]::GetTempFileName()
        $tmpErr = [System.IO.Path]::GetTempFileName()
        try {
            $proc = Start-Process -FilePath $GcloudPath -ArgumentList $CommandArgs -WindowStyle Hidden -PassThru -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr
            if (-not $proc.WaitForExit(60000)) {
                try { $proc.Kill() } catch { }
                $combinedText = "Timed out after 60 seconds while running: $CommandArgs"
                if ($attempt -lt 3) { Start-Sleep -Seconds $attempt }
                continue
            }

            $outText = Get-Content $tmpOut -Raw -ErrorAction SilentlyContinue
            $errText = Get-Content $tmpErr -Raw -ErrorAction SilentlyContinue
            $combinedText = "$errText`n$outText"

            if ($proc.ExitCode -eq 0) {
                return [PSCustomObject]@{ Success = $true; NotFound = $false; Output = $outText; Error = $errText; Text = $combinedText }
            }

            if ($combinedText -match $notFoundPattern) {
                return [PSCustomObject]@{ Success = $true; NotFound = $true; Output = $outText; Error = $errText; Text = $combinedText }
            }

            if ($attempt -lt 3) { Start-Sleep -Seconds $attempt }
        } catch {
            $combinedText = "$_"
            if ($attempt -lt 3) { Start-Sleep -Seconds $attempt }
        } finally {
            Remove-Item $tmpOut, $tmpErr -Force -ErrorAction SilentlyContinue
        }
    }

    if ($LogFailure) { Write-CleanupLog "WARN " "Failed $StepName : $combinedText" }
    return [PSCustomObject]@{ Success = $false; NotFound = $false; Output = ""; Error = $combinedText; Text = $combinedText }
}

function Get-ConsoleFolderChildren($FolderPath) {
    $folderPath = ConvertTo-GcsFolderPath $FolderPath
    if ([string]::IsNullOrWhiteSpace($folderPath)) { return @() }

    $folderUrl = "gs://$BucketName/$folderPath"
    $projectArg = if ([string]::IsNullOrWhiteSpace($ProjectId)) { "" } else { " --project `"$ProjectId`"" }
    $res = Invoke-GcloudStorageCommandWithRetry "listing Console child folders for $folderUrl" "storage folders list `"$folderUrl`" --format `"value(uri())`" --quiet$projectArg" $false
    if (-not $res.Success -or $res.NotFound) { return @() }

    $children = @()
    foreach ($line in ($res.Output -split "\r?\n")) {
        $folder = ConvertTo-GcsFolderPath $line
        if ([string]::IsNullOrWhiteSpace($folder) -or $folder -eq $folderPath) { continue }
        $children += $folder
    }
    return @($children | Sort-Object -Unique)
}

function Get-ConsoleRootFolderRecords {
    $projectArg = if ([string]::IsNullOrWhiteSpace($ProjectId)) { "" } else { " --project `"$ProjectId`"" }
    $bucketRootUrl = "gs://$BucketName/"
    $rootFolders = @()

    $res = Invoke-GcloudStorageCommandWithRetry "listing Console root folders for $bucketRootUrl" "storage ls `"$bucketRootUrl`" --quiet$projectArg" $false
    $listingText = "$($res.Output)`n$($res.Error)"
    if ([string]::IsNullOrWhiteSpace($listingText)) { $listingText = $res.Text }

    foreach ($line in ($listingText -split "\r?\n")) {
        $entry = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($entry) -or $entry -notmatch '^gs://' -or -not $entry.EndsWith('/')) { continue }

        $folder = ConvertTo-GcsFolderPath $entry
        if ([string]::IsNullOrWhiteSpace($folder)) { continue }

        $folderName = $folder.TrimEnd('/')
        if ($folderName.Contains('/')) { continue }
        $rootFolders += $folder
    }

    if ($rootFolders.Count -gt 0) {
        return @($rootFolders | Sort-Object -Unique)
    }

    if (-not $res.Success) {
        $detail = (($res.Text -replace "\s+", " ").Trim())
        if ($detail.Length -gt 500) { $detail = $detail.Substring(0, 500) }
        Write-CleanupLog "WARN " "Root folder reconcile could not list Console root for $bucketRootUrl : $detail"
        return @()
    }

    if ($res.NotFound) { return @() }

    return @($rootFolders | Sort-Object -Unique)
}

function Test-ConsoleFolderHasCloudChildren($FolderPath) {
    $folderPath = ConvertTo-GcsFolderPath $FolderPath
    if ([string]::IsNullOrWhiteSpace($folderPath)) { return $true }

    $folderUrl = "gs://$BucketName/$folderPath"
    $folderKey = $folderUrl.TrimEnd('/')
    $projectArg = if ([string]::IsNullOrWhiteSpace($ProjectId)) { "" } else { " --project `"$ProjectId`"" }
    $res = Invoke-GcloudStorageCommandWithRetry "checking folder contents for $folderUrl" "storage ls `"$folderUrl**`" --quiet$projectArg"

    if (-not $res.Success) { return $true }
    if ($res.NotFound) { return $false }

    foreach ($line in ($res.Output -split "\r?\n")) {
        $entry = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($entry) -or $entry -notmatch '^gs://') { continue }
        if ($entry.TrimEnd('/') -eq $folderKey) { continue }
        return $true
    }
    return $false
}

function Invoke-ConsoleFolderDeleteCleanup {
    param(
        [string]$FolderPath,
        [bool]$DeleteContents = $true
    )

    $folderPath = ConvertTo-GcsFolderPath $FolderPath
    if ([string]::IsNullOrWhiteSpace($folderPath)) { return $false }

    $folderUrl = "gs://$BucketName/$folderPath"
    $projectArg = if ([string]::IsNullOrWhiteSpace($ProjectId)) { "" } else { " --project `"$ProjectId`"" }
    $allStepsComplete = $true

    if ($DeleteContents) {
        $contentRes = Invoke-GcloudStorageCommandWithRetry "deleting remaining folder contents for $folderUrl" "storage rm `"$folderUrl**`" --recursive --continue-on-error --quiet$projectArg"
        if (-not $contentRes.Success) { $allStepsComplete = $false }

        foreach ($childFolder in @(Get-ConsoleFolderChildren $folderPath)) {
            Invoke-ConsoleFolderDeleteCleanup $childFolder $false | Out-Null
        }
    }

    foreach ($command in @(
        [PSCustomObject]@{ Name = "folder marker"; Args = "storage rm `"$folderUrl`" --quiet$projectArg" },
        [PSCustomObject]@{ Name = "Console folder record"; Args = "storage folders delete `"$folderUrl`" --quiet$projectArg" }
    )) {
        $res = Invoke-GcloudStorageCommandWithRetry "deleting $($command.Name) for $folderUrl" $command.Args
        if (-not $res.Success) { $allStepsComplete = $false }
    }

    Write-CleanupLog "INFO " "Console folder delete checked: $folderUrl"
    return $allStepsComplete
}

function Invoke-ConsoleFolderPruneEmptyParents($FolderPath) {
    $folderPath = ConvertTo-GcsFolderPath $FolderPath
    while (-not [string]::IsNullOrWhiteSpace($folderPath)) {
        if (Test-ConsoleFolderHasCloudChildren $folderPath) {
            Write-CleanupLog "INFO " "Console folder prune stopped at non-empty folder: gs://$BucketName/$folderPath"
            break
        }

        $deleted = Invoke-ConsoleFolderDeleteCleanup $folderPath $false
        if (-not $deleted) { break }

        Write-CleanupLog "INFO " "Empty Console folder pruned: gs://$BucketName/$folderPath"
        $folderPath = Get-GcsParentFolderPath $folderPath
    }
}

function Invoke-ConsoleRootFolderReconcile {
    if ([string]::IsNullOrWhiteSpace($DriveRoot) -or -not (Test-Path $DriveRoot)) {
        Write-CleanupLog "WARN " "Root folder reconcile skipped because mounted drive is unavailable: $DriveRoot"
        return
    }

    $mountedRootFolders = @{}
    try {
        foreach ($item in @(Get-ChildItem -LiteralPath $DriveRoot -Directory -Force -ErrorAction Stop)) {
            $mountedRootFolders[$item.Name] = $true
        }
    } catch {
        Write-CleanupLog "WARN " "Root folder reconcile could not read mounted drive $DriveRoot : $_"
        return
    }

    $checked = 0
    $deleted = 0
    $consoleRootFolders = @(Get-ConsoleRootFolderRecords)
    foreach ($folder in $consoleRootFolders) {
        $name = $folder.TrimEnd('/')
        if ($mountedRootFolders.ContainsKey($name)) { continue }

        $checked++
        if (Test-ConsoleFolderHasCloudChildren $folder) {
            Write-CleanupLog "INFO " "Root reconcile kept non-empty Console-only folder: gs://$BucketName/$folder"
            continue
        }

        if (Invoke-ConsoleFolderDeleteCleanup $folder $true) {
            $deleted++
            Write-CleanupLog "INFO " "Root reconcile pruned Console-only empty folder: gs://$BucketName/$folder"
        }
    }

    Write-CleanupLog "INFO " "Root folder reconcile completed for gs://$BucketName/ (console=$($consoleRootFolders.Count), mounted=$($mountedRootFolders.Count), checked=$checked, deleted=$deleted)"
}

Start-Sleep -Seconds 3
if ($Mode -eq "ReconcileRoot") {
    Invoke-ConsoleRootFolderReconcile
} elseif ($Mode -eq "Folder") {
    $folderPath = ConvertTo-GcsFolderPath $RelativePath
    if (-not [string]::IsNullOrWhiteSpace($folderPath)) {
        Invoke-ConsoleFolderDeleteCleanup $folderPath $true | Out-Null
        Invoke-ConsoleFolderPruneEmptyParents (Get-GcsParentFolderPath $folderPath)
    }
} else {
    Invoke-ConsoleFolderPruneEmptyParents (Get-GcsParentFolderPath $RelativePath)
}
'@

    Set-Content -LiteralPath $workerPath -Value $workerScript -Encoding UTF8
    return $workerPath
}

function Initialize-ConsoleFolderRootReconcileScheduler {
    $schedulerPath = Join-Path $configPath "console_folder_root_reconcile_scheduler.ps1"
    $schedulerScript = @'
param(
    [Parameter(Mandatory=$true)][string]$WorkerPath,
    [Parameter(Mandatory=$true)][string]$GcloudPath,
    [Parameter(Mandatory=$true)][string]$BucketName,
    [string]$ProjectId = "",
    [Parameter(Mandatory=$true)][string]$LogPath,
    [Parameter(Mandatory=$true)][string]$DriveRoot,
    [int]$IntervalMs = 15000
)

while ($true) {
    Start-Sleep -Milliseconds $IntervalMs
    try {
        & $WorkerPath -Mode ReconcileRoot -GcloudPath $GcloudPath -BucketName $BucketName -ProjectId $ProjectId -LogPath $LogPath -DriveRoot $DriveRoot
    } catch {
        Add-Content -Path $LogPath -Value "$(Get-Date -Format 'yyyy/MM/dd HH:mm:ss') WARN  : Root folder reconcile scheduler failed for gs://$BucketName/ : $_" -ErrorAction SilentlyContinue
    }
}
'@

    Set-Content -LiteralPath $schedulerPath -Value $schedulerScript -Encoding UTF8
    return $schedulerPath
}

function Start-ConsoleFolderCleanupProcess($EventData, $RelativePath, $Mode) {
    if (-not $EventData -or [string]::IsNullOrWhiteSpace($RelativePath) -or [string]::IsNullOrWhiteSpace($Mode)) { return }

    $workerPath = $EventData.WorkerPath
    if ([string]::IsNullOrWhiteSpace($workerPath) -or -not (Test-Path $workerPath)) { return }

    $powerShellExe = (Get-Command "powershell.exe" -ErrorAction SilentlyContinue).Source
    if ([string]::IsNullOrWhiteSpace($powerShellExe)) { return }

    $arguments = @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", "`"$workerPath`"",
        "-Mode", $Mode,
        "-GcloudPath", "`"$($EventData.GcloudPath)`"",
        "-BucketName", "`"$($EventData.BucketName)`"",
        "-ProjectId", "`"$($EventData.ProjectId)`"",
        "-LogPath", "`"$($EventData.LogPath)`"",
        "-RelativePath", "`"$RelativePath`""
    ) -join " "

    try {
        Start-Process -FilePath $powerShellExe -ArgumentList $arguments -WindowStyle Hidden | Out-Null
        Add-Content -Path $EventData.LogPath -Value "$(Get-Date -Format 'yyyy/MM/dd HH:mm:ss') INFO  : Console folder cleanup queued ($Mode): gs://$($EventData.BucketName)/$RelativePath" -ErrorAction SilentlyContinue
    } catch {
        Add-Content -Path $EventData.LogPath -Value "$(Get-Date -Format 'yyyy/MM/dd HH:mm:ss') WARN  : Failed to queue Console folder cleanup for $RelativePath : $_" -ErrorAction SilentlyContinue
    }
}

function Start-ConsoleFolderRootReconcileProcess($EventData) {
    if (-not $EventData) { return }

    $workerPath = $EventData.WorkerPath
    if ([string]::IsNullOrWhiteSpace($workerPath) -or -not (Test-Path $workerPath)) { return }

    $powerShellExe = (Get-Command "powershell.exe" -ErrorAction SilentlyContinue).Source
    if ([string]::IsNullOrWhiteSpace($powerShellExe)) { return }

    # Use forward slashes so a drive root like Q:\ does not escape the closing quote
    # when passed through Start-Process ArgumentList.
    $driveRootArg = ([string]$EventData.DriveRoot).Replace('\', '/')

    $arguments = @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", "`"$workerPath`"",
        "-Mode", "ReconcileRoot",
        "-GcloudPath", "`"$($EventData.GcloudPath)`"",
        "-BucketName", "`"$($EventData.BucketName)`"",
        "-ProjectId", "`"$($EventData.ProjectId)`"",
        "-LogPath", "`"$($EventData.LogPath)`"",
        "-DriveRoot", "`"$driveRootArg`""
    ) -join " "

    try {
        Start-Process -FilePath $powerShellExe -ArgumentList $arguments -WindowStyle Hidden | Out-Null
        Add-Content -Path $EventData.LogPath -Value "$(Get-Date -Format 'yyyy/MM/dd HH:mm:ss') INFO  : Console root folder reconcile queued: gs://$($EventData.BucketName)/" -ErrorAction SilentlyContinue
    } catch {
        Add-Content -Path $EventData.LogPath -Value "$(Get-Date -Format 'yyyy/MM/dd HH:mm:ss') WARN  : Failed to queue Console root folder reconcile for $($EventData.BucketName) : $_" -ErrorAction SilentlyContinue
    }
}

$global:PendingWatcherTimers = @{}

function Invoke-VfsPrewarm($DriveLetter) {
    if ([string]::IsNullOrWhiteSpace($DriveLetter)) { return }
    $rcPort = Get-RcloneRcPort $DriveLetter
    try {
        Invoke-RestMethod -Uri "http://127.0.0.1:$rcPort/vfs/refresh?recursive=true&_async=true" -Method Post -TimeoutSec 2 -ErrorAction Stop | Out-Null
    } catch { }
}

function Start-ConsoleFolderDeleteWatcher($MountConfig) {
    if (-not $MountConfig -or [string]::IsNullOrWhiteSpace($MountConfig.DriveLetter) -or [string]::IsNullOrWhiteSpace($MountConfig.BucketName)) { return }

    $driveKey = $MountConfig.DriveLetter.Trim().ToUpperInvariant()
    if ($global:PendingWatcherTimers.ContainsKey($driveKey)) {
        try { $global:PendingWatcherTimers[$driveKey].Stop() } catch { }
        $global:PendingWatcherTimers.Remove($driveKey)
    }

    $driveRoot = "$($MountConfig.DriveLetter.TrimEnd(':')):\"
    if (-not (Test-Path $driveRoot)) {
        if ($AutoMount -or $null -eq $window -or $global:WindowClosed) {
            for ($i = 0; $i -lt 20 -and -not (Test-Path $driveRoot); $i++) { Start-Sleep -Milliseconds 250 }
            if (-not (Test-Path $driveRoot)) { return }
        } else {
            $timer = New-Object System.Windows.Threading.DispatcherTimer
            $timer.Interval = [TimeSpan]::FromMilliseconds(400)
            $state = [PSCustomObject]@{ MountConfig = $MountConfig; DriveRoot = $driveRoot; DriveKey = $driveKey; Attempts = 0 }
            $timer.Tag = $state
            $timer.Add_Tick({
                param($sender, $e)
                $s = $sender.Tag
                $s.Attempts++
                if (Test-Path $s.DriveRoot) {
                    $sender.Stop()
                    if ($global:PendingWatcherTimers.ContainsKey($s.DriveKey)) { $global:PendingWatcherTimers.Remove($s.DriveKey) }
                    Invoke-VfsPrewarm $s.MountConfig.DriveLetter
                    Start-ConsoleFolderDeleteWatcher $s.MountConfig
                    Update-Sidebar
                } elseif ($s.Attempts -ge 25 -or $global:WindowClosed) {
                    $sender.Stop()
                    if ($global:PendingWatcherTimers.ContainsKey($s.DriveKey)) { $global:PendingWatcherTimers.Remove($s.DriveKey) }
                    if (-not $global:WindowClosed) { Update-Sidebar }
                }
            })
            $global:PendingWatcherTimers[$driveKey] = $timer
            $timer.Start()
            return
        }
    }

    Invoke-VfsPrewarm $MountConfig.DriveLetter

    $gCmd = Get-GcloudExe
    if (-not $gCmd) { return }

    Stop-ConsoleFolderDeleteWatcher $MountConfig.DriveLetter
    $cleanupWorkerPath = Initialize-ConsoleFolderCleanupWorker

    $watcher = New-Object System.IO.FileSystemWatcher
    $watcher.Path = $driveRoot
    $watcher.IncludeSubdirectories = $true
    $watcher.NotifyFilter = [System.IO.NotifyFilters]::DirectoryName
    $watcher.EnableRaisingEvents = $true

    $eventName = "GCSMountConsoleFolderDeleted_$($MountConfig.DriveLetter.TrimEnd(':'))"
    $data = [PSCustomObject]@{
        GcloudPath = $gCmd
        BucketName = $MountConfig.BucketName
        DriveRoot = ([System.IO.Path]::GetFullPath($driveRoot))
        ProjectId = $MountConfig.ProjectId
        LogPath = $global:logPath
        WorkerPath = $cleanupWorkerPath
    }

    $driveSubscription = Register-ObjectEvent -InputObject $watcher -EventName Deleted -SourceIdentifier $eventName -MessageData $data -Action {
        $fullPath = $Event.SourceEventArgs.FullPath
        $eventData = $Event.MessageData
        $driveRoot = $eventData.DriveRoot

        if ([string]::IsNullOrWhiteSpace($fullPath) -or -not $fullPath.StartsWith($driveRoot, [System.StringComparison]::OrdinalIgnoreCase)) { return }

        $relativePath = $fullPath.Substring($driveRoot.Length).Trim('\', '/')
        if ([string]::IsNullOrWhiteSpace($relativePath)) { return }

        $relativePath = $relativePath.Replace('\', '/')
        Start-ConsoleFolderCleanupProcess $eventData $relativePath "Folder"
    }

    $rcloneLogPath = Get-MountLogPath $MountConfig.DriveLetter
    if (-not (Test-Path $rcloneLogPath)) { New-Item -ItemType File -Path $rcloneLogPath -Force | Out-Null }

    $logWatcher = New-Object System.IO.FileSystemWatcher
    $logWatcher.Path = [System.IO.Path]::GetDirectoryName($rcloneLogPath)
    $logWatcher.Filter = [System.IO.Path]::GetFileName($rcloneLogPath)
    $logWatcher.NotifyFilter = [System.IO.NotifyFilters]'LastWrite, Size, FileName'
    $logWatcher.EnableRaisingEvents = $true

    $logData = [PSCustomObject]@{
        GcloudPath = $gCmd
        BucketName = $MountConfig.BucketName
        ProjectId = $MountConfig.ProjectId
        LogPath = $global:logPath
        RcloneLogPath = $rcloneLogPath
        WorkerPath = $cleanupWorkerPath
        Offset = (Get-Item $rcloneLogPath).Length
        PartialLine = ""
    }

    $logSubscription = Register-ObjectEvent -InputObject $logWatcher -EventName Changed -SourceIdentifier "$($eventName)_RcloneLog" -MessageData $logData -Action {
        Start-Sleep -Milliseconds 250

        $eventData = $Event.MessageData
        if (-not (Test-Path $eventData.RcloneLogPath)) { return }

        $file = Get-Item $eventData.RcloneLogPath -ErrorAction SilentlyContinue
        if (-not $file) { return }
        if ($file.Length -lt $eventData.Offset) {
            $eventData.Offset = 0
            $eventData.PartialLine = ""
        }
        if ($file.Length -eq $eventData.Offset) { return }

        $stream = $null
        $reader = $null
        try {
            $stream = [System.IO.File]::Open($eventData.RcloneLogPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            $stream.Seek([int64]$eventData.Offset, [System.IO.SeekOrigin]::Begin) | Out-Null
            $reader = New-Object System.IO.StreamReader($stream)
            $newText = $reader.ReadToEnd()
            $eventData.Offset = $stream.Position
        } catch {
            return
        } finally {
            if ($reader) { $reader.Dispose() }
            if ($stream) { $stream.Dispose() }
        }

        if ([string]::IsNullOrWhiteSpace($newText)) { return }

        $text = "$($eventData.PartialLine)$newText"
        $endsWithNewLine = $text.EndsWith("`n") -or $text.EndsWith("`r")
        $lines = @($text -split "\r?\n")

        if (-not $endsWithNewLine -and $lines.Count -gt 0) {
            $eventData.PartialLine = $lines[-1]
            if ($lines.Count -gt 1) {
                $lines = $lines[0..($lines.Count - 2)]
            } else {
                $lines = @()
            }
        } else {
            $eventData.PartialLine = ""
        }

        foreach ($line in $lines) {
            if ($line -match '^\d{4}/\d{2}/\d{2}\s+\d{2}:\d{2}:\d{2}\s+INFO\s+:\s+(?<folder>.+):\s+Removing directory\s*$') {
                Start-ConsoleFolderCleanupProcess $eventData $matches.folder "Folder"
            } elseif ($line -match '^\d{4}/\d{2}/\d{2}\s+\d{2}:\d{2}:\d{2}\s+INFO\s+:\s+(?<file>.+):\s+vfs cache:\s+removed cache file as file deleted\s*$') {
                Start-ConsoleFolderCleanupProcess $eventData $matches.file "File"
            }
        }
    }

    Add-Content -Path $global:logPath -Value "$(Get-Date -Format 'yyyy/MM/dd HH:mm:ss') INFO  : Console folder delete watcher started for $($MountConfig.DriveLetter)" -ErrorAction SilentlyContinue

    $rootReconcileProcess = $null
    $schedulerPath = Initialize-ConsoleFolderRootReconcileScheduler
    $powerShellExe = (Get-Command "powershell.exe" -ErrorAction SilentlyContinue).Source
    if ($powerShellExe -and (Test-Path $schedulerPath)) {
        $driveRootArg = ([string]$data.DriveRoot).Replace('\', '/')
        $schedulerArguments = @(
            "-NoProfile",
            "-ExecutionPolicy", "Bypass",
            "-File", "`"$schedulerPath`"",
            "-WorkerPath", "`"$cleanupWorkerPath`"",
            "-GcloudPath", "`"$($data.GcloudPath)`"",
            "-BucketName", "`"$($data.BucketName)`"",
            "-ProjectId", "`"$($data.ProjectId)`"",
            "-LogPath", "`"$($data.LogPath)`"",
            "-DriveRoot", "`"$driveRootArg`"",
            "-IntervalMs", ([string]$global:ConsoleRootReconcileIntervalMs)
        ) -join " "

        try {
            $rootReconcileProcess = Start-Process -FilePath $powerShellExe -ArgumentList $schedulerArguments -WindowStyle Hidden -PassThru
            Add-Content -Path $global:logPath -Value "$(Get-Date -Format 'yyyy/MM/dd HH:mm:ss') INFO  : Console root folder reconcile scheduler started for $($MountConfig.DriveLetter)" -ErrorAction SilentlyContinue
        } catch {
            Add-Content -Path $global:logPath -Value "$(Get-Date -Format 'yyyy/MM/dd HH:mm:ss') WARN  : Failed to start Console root folder reconcile scheduler for $($MountConfig.DriveLetter) : $_" -ErrorAction SilentlyContinue
        }
    }

    $global:FolderDeleteWatchers[$MountConfig.DriveLetter.Trim().ToUpperInvariant()] = [PSCustomObject]@{
        DriveWatcher = $watcher
        DriveSubscription = $driveSubscription
        LogWatcher = $logWatcher
        LogSubscription = $logSubscription
        RootReconcileTimer = $null
        RootReconcileSubscription = $null
        RootReconcileProcess = $rootReconcileProcess
    }

    Start-ConsoleFolderRootReconcileProcess $data
}

function Stop-MountJob($DriveLetter) {
    if ([string]::IsNullOrWhiteSpace($DriveLetter)) { return }
    $driveKey = $DriveLetter.Trim().ToUpperInvariant()
    if ($global:PendingWatcherTimers.ContainsKey($driveKey)) {
        try { $global:PendingWatcherTimers[$driveKey].Stop() } catch { }
        $global:PendingWatcherTimers.Remove($driveKey)
    }

    Stop-ConsoleFolderDeleteWatcher $DriveLetter

    $pidToKill = Get-MountPID $DriveLetter
    $driveRoot = "$($DriveLetter.TrimEnd(':')):\"
    $driveExists = Test-Path $driveRoot

    if ($pidToKill) {
        # Ask rclone to quit gracefully first so WinFsp unmounts cleanly without leaving a ghost drive
        try {
            $rcPort = Get-RcloneRcPort $DriveLetter
            Invoke-RestMethod -Uri "http://127.0.0.1:$rcPort/core/quit" -Method Post -TimeoutSec 2 -ErrorAction SilentlyContinue | Out-Null
            Start-Sleep -Milliseconds 500
        } catch { }
        if (Get-Process -Id $pidToKill -ErrorAction SilentlyContinue) {
            Stop-Process -Id $pidToKill -Force -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 300
        }
    }

    # Always clean up any stale network/subst mapping if the drive existed or a process was stopped
    if ($pidToKill -or $driveExists) {
        Invoke-SilentProcess "cmd.exe" "/c net use $DriveLetter /delete /y" | Out-Null
        Invoke-SilentProcess "cmd.exe" "/c subst $DriveLetter /d" | Out-Null
    }
}

function Get-WinFspNetworkProviderStatus {
    $svcPath = "HKLM:\SYSTEM\CurrentControlSet\Services\WinFsp.Np\NetworkProvider"
    $orderPath = "HKLM:\SYSTEM\CurrentControlSet\Control\NetworkProvider\Order"
    $hwOrderPath = "HKLM:\SYSTEM\CurrentControlSet\Control\NetworkProvider\HwOrder"

    $svcInstalled = Test-Path $svcPath
    $orderVal = ""
    $hwOrderVal = ""
    try { $orderVal = [string](Get-ItemPropertyValue -Path $orderPath -Name "ProviderOrder" -ErrorAction Stop) } catch { }
    try { $hwOrderVal = [string](Get-ItemPropertyValue -Path $hwOrderPath -Name "ProviderOrder" -ErrorAction Stop) } catch { }

    $orderItems = @($orderVal -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $hwOrderItems = @($hwOrderVal -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })

    $inOrder = $orderItems -contains "WinFsp.Np"
    $inHwOrder = $hwOrderItems -contains "WinFsp.Np"
    $corruptedSplit = (($orderVal -match '(?i)(^|,)WinFsp,Np(,|$)') -or ($hwOrderVal -match '(?i)(^|,)WinFsp,Np(,|$)'))

    $isHealthy = $svcInstalled -and $inOrder -and $inHwOrder -and (-not $corruptedSplit)
    $reason = ""
    if (-not $svcInstalled) {
        $reason = "WinFsp.Np network provider service is not registered in HKLM."
    } elseif ($corruptedSplit) {
        $reason = "Windows NetworkProvider ProviderOrder contains corrupted 'WinFsp,Np' instead of 'WinFsp.Np'."
    } elseif (-not $inOrder -or -not $inHwOrder) {
        $reason = "WinFsp.Np is missing from Windows NetworkProvider Order/HwOrder."
    }

    return [PSCustomObject]@{
        IsHealthy         = $isHealthy
        ServiceInstalled  = $svcInstalled
        OrderValue        = $orderVal
        HwOrderValue      = $hwOrderVal
        HasCorruptedSplit = $corruptedSplit
        Reason            = $reason
    }
}

function Format-RepairedProviderOrder([string]$CurrentValue) {
    $fixed = [regex]::Replace($CurrentValue, '(?i)(^|,)WinFsp,Np(?=,|$)', '${1}WinFsp.Np')
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($item in ($fixed -split ',')) {
        $t = $item.Trim()
        if ($t -and -not ($parts -contains $t)) {
            $parts.Add($t)
        }
    }
    if (-not ($parts -contains "WinFsp.Np")) {
        $parts.Insert(0, "WinFsp.Np")
    }
    return ($parts -join ',')
}

function Repair-WinFspNetworkProviderOrder {
    $status = Get-WinFspNetworkProviderStatus
    if ($status.IsHealthy) { return $true }
    if (-not $status.ServiceInstalled) { return $false }

    $newOrder = Format-RepairedProviderOrder $status.OrderValue
    $newHwOrder = Format-RepairedProviderOrder $status.HwOrderValue

    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    try {
        if ($isAdmin) {
            Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control\NetworkProvider\Order" -Name "ProviderOrder" -Value $newOrder -ErrorAction Stop
            Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control\NetworkProvider\HwOrder" -Name "ProviderOrder" -Value $newHwOrder -ErrorAction Stop
        } else {
            $escOrder = $newOrder.Replace("'", "''")
            $escHwOrder = $newHwOrder.Replace("'", "''")
            $cmd = "Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\NetworkProvider\Order' -Name 'ProviderOrder' -Value '$escOrder'; Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\NetworkProvider\HwOrder' -Name 'ProviderOrder' -Value '$escHwOrder'"
            $proc = Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", $cmd) -Verb RunAs -WindowStyle Hidden -Wait -PassThru -ErrorAction Stop
            if ($proc.ExitCode -ne 0) { return $false }
        }
    } catch {
        return $false
    }

    return (Get-WinFspNetworkProviderStatus).IsHealthy
}

function Start-MountJob($MountConfig) {
    $rCmd = Get-RcloneExe
    if (-not $rCmd) {
        if (-not $AutoMount) { [System.Windows.MessageBox]::Show("Rclone not found. Please set the path in Settings.", "Error", 0, 16) }
        return $false
    }

    $projFlag = if ([string]::IsNullOrWhiteSpace($MountConfig.ProjectId)) { "" } else { "--gcs-project-number `"$($MountConfig.ProjectId)`"" }

    # VALIDATION GATEKEEPER
    $valRes = Invoke-SilentProcess $rCmd "lsf `"gcs_base:$($MountConfig.BucketName)`" --max-depth 1 $projFlag"
    
    if ($valRes.ExitCode -ne 0) {
        if (-not $AutoMount) {
            [System.Windows.MessageBox]::Show("Validation Failed! Cannot access bucket '$($MountConfig.BucketName)'.`n`nPlease verify the exact name and your permissions.`n`nRclone Details:`n$($valRes.Error)", "Access Denied", 0, 16)
        }
        return $false
    }

    Stop-MountJob $MountConfig.DriveLetter

    Set-ConfigDefaults $global:appConfig | Out-Null

    $cDir = Get-GlobalConfigValue "CacheDir"
    $cSize = Convert-ToPositiveIntegerText (Get-GlobalConfigValue "CacheMaxSize") "20" 1 1048576
    $cAge = Convert-ToPositiveIntegerText (Get-GlobalConfigValue "CacheMaxAge") "1" 1 8760
    $transferCount = Convert-ToPositiveIntegerText (Get-GlobalConfigValue "TransferCount") "8" 1 128
    $checkerCount = Convert-ToPositiveIntegerText (Get-GlobalConfigValue "CheckerCount") "16" 1 256
    $bufferSizeMb = Convert-ToPositiveIntegerText (Get-GlobalConfigValue "BufferSizeMb") "64" 1 4096
    $readAheadMb = Convert-ToPositiveIntegerText (Get-GlobalConfigValue "ReadAheadMb") "256" 0 65536
    $multiThreadStreams = Convert-ToPositiveIntegerText (Get-GlobalConfigValue "MultiThreadStreams") "8" 1 12
    $chunkSizeMb = Convert-ToPositiveIntegerText (Get-GlobalConfigValue "ChunkSizeMb") "64" 1 4096
    $dirCacheTimeMin = Convert-ToPositiveIntegerText (Get-GlobalConfigValue "DirCacheTimeMin") "5" 0 10080
    $attrTimeoutSec = Convert-ToPositiveIntegerText (Get-GlobalConfigValue "AttrTimeoutSec") "10" 0 3600
    $fastFingerprint = (Convert-ToBoolText (Get-GlobalConfigValue "FastFingerprint") "True") -eq "True"
    $noChecksum = (Convert-ToBoolText (Get-GlobalConfigValue "NoChecksum") "False") -eq "True"
    $noModtime = (Convert-ToBoolText (Get-GlobalConfigValue "NoModtime") "False") -eq "True"
    $networkMode = (Convert-ToBoolText (Get-GlobalConfigValue "NetworkMode") "False") -eq "True"

    $useHttp11 = ((Convert-ToBoolText (Get-GlobalConfigValue "DisableHttp2") "False") -eq "True")
    $httpArgs = if ($useHttp11) { "--disable-http2" } else { "" }
    $networkArgs = ""
    if ($networkMode) {
        $npStatus = Get-WinFspNetworkProviderStatus
        if ($npStatus.IsHealthy) {
            $networkArgs = "--network-mode"
        } else {
            Add-Content -Path $global:logPath -Value "$(Get-Date -Format 'yyyy/MM/dd HH:mm:ss') WARN  : Bypassing --network-mode for $($MountConfig.DriveLetter) to prevent 'Disconnected Network Drive' in File Explorer ($($npStatus.Reason))" -ErrorAction SilentlyContinue
        }
    }

    # GCS has no native folder objects or change polling, so preserve directory markers.
    # Directory cache time controls how long listings are cached before re-reading from GCS.
    # A value of 0 minutes falls back to a short 15s window so Explorer still sees changes quickly.
    $rcPort = Get-RcloneRcPort $MountConfig.DriveLetter
    $dirCacheTimeFlag = if ([int]$dirCacheTimeMin -le 0) { "15s" } else { "$($dirCacheTimeMin)m" }
    $readTuningArgs = "--attr-timeout $($attrTimeoutSec)s"
    if ($fastFingerprint) { $readTuningArgs += " --vfs-fast-fingerprint" }
    if ($noChecksum) { $readTuningArgs += " --no-checksum" }
    if ($noModtime) { $readTuningArgs += " --no-modtime" }
    $cacheArgs = "--vfs-cache-mode full --cache-dir `"$cDir`" --vfs-cache-max-size $($cSize)G --vfs-cache-max-age $($cAge)h --dir-cache-time $dirCacheTimeFlag --poll-interval 0 $readTuningArgs --buffer-size $($bufferSizeMb)M --vfs-read-ahead $($readAheadMb)M --vfs-read-chunk-size $($chunkSizeMb)M --vfs-read-chunk-streams $multiThreadStreams --async-read"
    $performanceArgs = "--transfers $transferCount --checkers $checkerCount --multi-thread-streams $multiThreadStreams --multi-thread-cutoff 64M --multi-thread-chunk-size $($chunkSizeMb)M"
    $rcArgs = "--rc --rc-addr 127.0.0.1:$rcPort --rc-no-auth"
    $gcsArgs = Get-GcsCompatibilityArgs
    $mountLogPath = Get-MountLogPath $MountConfig.DriveLetter
    $mountArgs = "mount `"gcs_base:$($MountConfig.BucketName)`" $($MountConfig.DriveLetter) --volname `"$($MountConfig.BucketName)`" $networkArgs $cacheArgs $performanceArgs $httpArgs $gcsArgs $rcArgs --links --log-level INFO --log-file `"$mountLogPath`" $projFlag"

    Add-Content -Path $global:logPath -Value "$(Get-Date -Format 'yyyy/MM/dd HH:mm:ss') INFO  : Launching mount $($MountConfig.DriveLetter) -> `"$rCmd`" $mountArgs" -ErrorAction SilentlyContinue

    $mountProc = $null
    try {
        $mountProc = Start-Process -FilePath $rCmd -ArgumentList $mountArgs -WindowStyle Hidden -PassThru -ErrorAction Stop
    } catch {
        if (-not $AutoMount) {
            [System.Windows.MessageBox]::Show("Failed to start rclone.exe:`n`n$($_.Exception.Message)", "Mount Launch Error", 0, 16)
        }
        return $false
    }

    # Brief check so fast failures (e.g. WinFsp missing / invalid flag) surface immediately with log details
    for ($w = 0; $w -lt 8; $w++) {
        Start-Sleep -Milliseconds 150
        if ($mountProc.HasExited) { break }
        if (Test-Path "$($MountConfig.DriveLetter.TrimEnd(':')):\") { break }
    }

    if ($mountProc.HasExited) {
        $logTail = ""
        if (Test-Path $mountLogPath) {
            $logTail = (Get-Content -Path $mountLogPath -Tail 15 -ErrorAction SilentlyContinue) -join "`n"
        }
        if ([string]::IsNullOrWhiteSpace($logTail)) {
            $logTail = "No log written to $mountLogPath. Check that WinFsp is installed and your cache directory is writable."
        }
        Add-Content -Path $global:logPath -Value "$(Get-Date -Format 'yyyy/MM/dd HH:mm:ss') ERROR : Mount $($MountConfig.DriveLetter) exited early (code $($mountProc.ExitCode)): $logTail" -ErrorAction SilentlyContinue
        if (-not $AutoMount) {
            [System.Windows.MessageBox]::Show("Mount failed for $($MountConfig.DriveLetter) (exit code $($mountProc.ExitCode)).`n`nDetails:`n$logTail", "Mount Failed", 0, 16)
        }
        return $false
    }

    Start-ConsoleFolderDeleteWatcher $MountConfig
    return $true
}

# --- 5. Main GUI Definition ---
[xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="GCS Bucket Mounting Tool v2.3.4" Width="800" MinWidth="800" SizeToContent="Height" MinHeight="430" Background="#F1F5F9" WindowStartupLocation="CenterScreen" FontFamily="Segoe UI" ResizeMode="CanMinimize">
    <Window.Resources>
        <Style TargetType="Label"><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Foreground" Value="#334155"/><Setter Property="Margin" Value="0,8,0,2"/><Setter Property="FontSize" Value="12.5"/><Setter Property="Padding" Value="0,2"/></Style>
        <Style TargetType="TextBox">
            <Setter Property="Padding" Value="8,4"/><Setter Property="BorderBrush" Value="#CBD5E1"/><Setter Property="BorderThickness" Value="1"/><Setter Property="Background" Value="White"/><Setter Property="Height" Value="32"/><Setter Property="FontSize" Value="13"/><Setter Property="VerticalContentAlignment" Value="Center"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="TextBox">
                        <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="6">
                            <ScrollViewer x:Name="PART_ContentHost" Margin="2,0"/>
                        </Border>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="Button">
            <Setter Property="Foreground" Value="White"/><Setter Property="BorderThickness" Value="0"/><Setter Property="FontSize" Value="13"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Opacity" Value="0.88"/></Trigger>
                            <Trigger Property="IsPressed" Value="True"><Setter TargetName="bd" Property="Opacity" Value="0.76"/></Trigger>
                            <Trigger Property="IsEnabled" Value="False"><Setter TargetName="bd" Property="Opacity" Value="0.42"/><Setter Property="Cursor" Value="Arrow"/></Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>
    
    <Grid>
        <Grid.ColumnDefinitions>
            <ColumnDefinition Width="265"/>
            <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>

        <Border Grid.Column="0" Background="#0F172A" Padding="12">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="*"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>
                <TextBlock Text="Configured Drives" Foreground="#F8FAFC" FontWeight="Bold" FontSize="15.5" Margin="0,0,0,1" Grid.Row="0"/>
                <TextBlock Text="Select to control · Double-click to edit" Foreground="#94A3B8" FontSize="11" Margin="0,0,0,8" Grid.Row="1"/>
                <ListBox Name="lstMounts" Grid.Row="2" MaxHeight="280" Background="Transparent" BorderThickness="0" Foreground="White" FontSize="13" ScrollViewer.HorizontalScrollBarVisibility="Disabled">
                    <ListBox.ItemContainerStyle>
                        <Style TargetType="ListBoxItem">
                            <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
                            <Setter Property="Padding" Value="0"/>
                            <Setter Property="Margin" Value="0,0,0,5"/>
                            <Setter Property="Background" Value="Transparent"/>
                            <Setter Property="Template">
                                <Setter.Value>
                                    <ControlTemplate TargetType="ListBoxItem">
                                        <Border x:Name="card" Background="#1E293B" BorderBrush="#334155" BorderThickness="1" CornerRadius="7" Padding="9,6" Cursor="Hand">
                                            <ContentPresenter/>
                                        </Border>
                                        <ControlTemplate.Triggers>
                                            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="card" Property="Background" Value="#273549"/></Trigger>
                                            <Trigger Property="IsSelected" Value="True"><Setter TargetName="card" Property="Background" Value="#1E3A5F"/><Setter TargetName="card" Property="BorderBrush" Value="#3B82F6"/></Trigger>
                                        </ControlTemplate.Triggers>
                                    </ControlTemplate>
                                </Setter.Value>
                            </Setter>
                        </Style>
                    </ListBox.ItemContainerStyle>
                    <ListBox.ItemTemplate>
                        <DataTemplate>
                            <Grid>
                                <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
                                <TextBlock Grid.Row="0" Text="{Binding DisplayName}" FontWeight="SemiBold" Foreground="#F8FAFC" TextTrimming="CharacterEllipsis"/>
                                <StackPanel Grid.Row="1" Orientation="Horizontal" Margin="0,4,0,0">
                                    <Border Background="{Binding StatusBg}" CornerRadius="10" Padding="7,1" Margin="0,0,6,0">
                                        <TextBlock Text="{Binding Status}" FontSize="10" FontWeight="Bold" Foreground="{Binding StatusFg}"/>
                                    </Border>
                                    <TextBlock Text="{Binding MetaTag}" FontSize="10" Foreground="#94A3B8" VerticalAlignment="Center"/>
                                </StackPanel>
                            </Grid>
                        </DataTemplate>
                    </ListBox.ItemTemplate>
                </ListBox>
                <StackPanel Grid.Row="3" Margin="0,8,0,0">
                    <Grid Margin="0,0,0,6">
                        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="6"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                        <Button Name="btnOpenDrive" Grid.Column="0" Content="Open Drive" Height="30" FontSize="12.5" Background="#3B82F6" IsEnabled="False" ToolTip="Open the selected mounted drive in Windows File Explorer."/>
                        <Button Name="btnPreloadFolders" Grid.Column="2" Content="Preload" Height="30" FontSize="12.5" Background="#0EA5E9" IsEnabled="False" ToolTip="Browse and select folders on the mounted drive to warm directory listings and cache files locally."/>
                    </Grid>
                    <Grid Margin="0,0,0,6">
                        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="6"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                        <Button Name="btnConnect" Grid.Column="0" Content="Connect" Height="30" FontSize="12.5" Background="#10B981" IsEnabled="False"/>
                        <Button Name="btnDisconnect" Grid.Column="2" Content="Disconnect" Height="30" FontSize="12.5" Background="#F59E0B" IsEnabled="False"/>
                    </Grid>
                    <Grid>
                        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="6"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                        <Button Name="btnGlobalSet" Grid.Column="0" Content="Settings" Height="30" FontSize="12.5" Background="#475569" ToolTip="Configure Custom OAuth, cache limits, transfer tuning, and read optimization."/>
                        <Button Name="btnUserGuide" Grid.Column="2" Content="User Guide" Height="30" FontSize="12.5" Background="#6366F1" ToolTip="Open the interactive tutorial, performance guide, and NMFS OAuth request instructions."/>
                    </Grid>
                </StackPanel>
            </Grid>
        </Border>

        <Border Grid.Column="1" Padding="18,14" Background="#F1F5F9">
            <StackPanel Name="pnlEditor" IsEnabled="True">
                <Grid Margin="0,0,0,10">
                    <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                    <TextBlock Name="txtEditorTitle" Text="Connection Settings" FontSize="19" FontWeight="Bold" Foreground="#0F172A" VerticalAlignment="Center"/>
                    <Button Name="btnResetForm" Grid.Column="1" Content="New Drive" Background="#64748B" Width="88" Height="30" FontSize="12.5" Margin="0,0,8,0"/>
                    <Button Name="btnDelete" Grid.Column="2" Content="Delete" Background="#EF4444" Width="74" Height="30" FontSize="12.5" IsEnabled="False"/>
                </Grid>

                <Border Background="#FFFFFF" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="12" Margin="0,0,0,10">
                    <Grid>
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="Auto"/>
                            <ColumnDefinition Width="*"/>
                        </Grid.ColumnDefinitions>
                        <Button Name="btnSignIn" Grid.Column="0" Content="Sign In to Google Cloud" Background="#3B82F6" Width="170" Height="32" FontSize="12.5"/>
                        <TextBlock Name="txtAuthStatus" Grid.Column="1" Text="[LOCKED] Form locked. Please sign in first." Foreground="#EF4444" FontWeight="SemiBold" FontSize="12.5" VerticalAlignment="Center" Margin="12,0,0,0" TextWrapping="Wrap"/>
                    </Grid>
                </Border>

                <Border Background="#FFFFFF" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="14" Margin="0,0,0,10">
                    <StackPanel Name="pnlMountDetails" IsEnabled="False">
                        <Label Content="Project ID (Optional)" Margin="0,0,0,2"/>
                        <Grid>
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="120"/>
                            </Grid.ColumnDefinitions>
                            <TextBox Name="txtProject" Grid.Column="0" Height="30" ToolTip="Required if you want to Fetch a list of buckets. Optional if manually typing bucket name." />
                            <Button Name="btnFetchBuckets" Grid.Column="1" Content="Fetch Buckets" Height="30" FontSize="12.5" Background="#3B82F6" Margin="8,0,0,0"/>
                        </Grid>

                        <Grid Margin="0,6,0,0">
                            <Grid.ColumnDefinitions><ColumnDefinition Width="2*"/><ColumnDefinition Width="10"/><ColumnDefinition Width="1*"/></Grid.ColumnDefinitions>
                            <StackPanel Grid.Column="0">
                                <Label Content="Bucket Name (Required)" Margin="0,4,0,2"/>
                                <ComboBox Name="cmbBucket" Height="30" FontSize="13" VerticalContentAlignment="Center" IsEditable="True"/>
                            </StackPanel>
                            <StackPanel Grid.Column="2">
                                <Label Content="Drive Letter" Margin="0,4,0,2"/>
                                <ComboBox Name="cmbDrive" Height="30" FontSize="13" VerticalContentAlignment="Center"/>
                            </StackPanel>
                        </Grid>

                        <CheckBox Name="chkAutoMount" Content="Auto-mount this drive at Windows login" FontSize="12.5" Foreground="#334155" FontWeight="SemiBold" Margin="0,12,0,12"/>

                        <Button Name="btnSaveMount" Content="Save and Mount" Height="36" Background="#10B981"/>
                    </StackPanel>
                </Border>

                <Border Background="#EEF2FF" BorderBrush="#C7D2FE" BorderThickness="1" CornerRadius="8" Padding="12,10">
                    <Grid>
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <StackPanel Grid.Column="0" VerticalAlignment="Center" Margin="0,0,10,0">
                            <TextBlock Text="Need help tuning performance or hitting Google sign-in rate limits?" FontWeight="Bold" FontSize="12" Foreground="#1E1B4B" TextWrapping="Wrap"/>
                            <TextBlock Text="Open the interactive User Guide for tutorials, tuning presets, and NMFS OCIO Custom OAuth instructions." FontSize="11.5" Foreground="#4338CA" TextWrapping="Wrap" Margin="0,2,0,0"/>
                        </StackPanel>
                        <Button Name="btnQuickGuide" Grid.Column="1" Content="Open Guide" Width="96" Height="30" FontSize="12" Background="#4F46E5" VerticalAlignment="Center"/>
                    </Grid>
                </Border>
            </StackPanel>
        </Border>
    </Grid>
</Window>
"@

# --- 6. Global Settings XAML ---
[string]$globalSetXamlString = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Global Settings" Width="620" SizeToContent="Height" MaxHeight="700" MinHeight="380" Background="#F1F5F9" WindowStartupLocation="CenterOwner" FontFamily="Segoe UI" ResizeMode="CanMinimize">
    <Window.Resources>
        <Style TargetType="Button">
            <Setter Property="BorderThickness" Value="0"/><Setter Property="FontSize" Value="12.5"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Opacity" Value="0.88"/></Trigger>
                            <Trigger Property="IsPressed" Value="True"><Setter TargetName="bd" Property="Opacity" Value="0.76"/></Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>
    <ScrollViewer VerticalScrollBarVisibility="Auto">
        <Border Padding="20"><StackPanel>

            <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#64748B" FontWeight="SemiBold" Margin="0,0,0,12">
                Note: Rclone and WinFSP folder paths are optional if already configured in your system PATH. Hover over any setting for detailed guidance.
            </TextBlock>

            <Border Background="#FFFFFF" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="14" Margin="0,0,0,12">
                <StackPanel>
                    <TextBlock Text="Google Drive API - Custom OAuth Client (Optional)" FontWeight="Bold" FontSize="14.5" Foreground="#0F172A" Margin="0,0,0,4"/>
                    <TextBlock Text="Optional. Leave blank to use rclone's shared built-in credentials. To use a custom Client ID: enter values, click Save Settings, then click Sign In / Re-Authenticate." FontSize="11.5" FontStyle="Italic" Foreground="#64748B" TextWrapping="Wrap" Margin="0,0,0,10"/>
                    <Grid Margin="0,0,0,8">
                        <Grid.ColumnDefinitions><ColumnDefinition Width="105"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                        <Label Grid.Column="0" Content="Client ID:" VerticalAlignment="Center" Padding="0,2"/>
                        <TextBox Name="txtOAuthClientId" Grid.Column="1" Height="30" VerticalContentAlignment="Center" Padding="6,2" ToolTip="Optional custom Google OAuth2 Client ID for rclone.&#10;Leave blank to use rclone's default shared client."/>
                    </Grid>
                    <Grid Margin="0,0,0,6">
                        <Grid.ColumnDefinitions><ColumnDefinition Width="105"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                        <Label Grid.Column="0" Content="Client Secret:" VerticalAlignment="Center" Padding="0,2"/>
                        <PasswordBox Name="pwdOAuthClientSecret" Grid.Column="1" Height="30" VerticalContentAlignment="Center" Padding="6,2" ToolTip="Optional custom Google OAuth2 Client Secret (encrypted with Windows DPAPI on save)."/>
                        <TextBox Name="txtOAuthClientSecret" Grid.Column="1" Height="30" VerticalContentAlignment="Center" Padding="6,2" Visibility="Collapsed" ToolTip="Optional custom Google OAuth2 Client Secret (encrypted with Windows DPAPI on save)."/>
                    </Grid>
                    <Grid>
                        <Grid.ColumnDefinitions><ColumnDefinition Width="105"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                        <CheckBox Name="chkShowOAuthSecret" Grid.Column="1" Content="Show Secret" Foreground="#475569" FontSize="12"/>
                    </Grid>
                </StackPanel>
            </Border>

            <Border Background="#FFFFFF" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="14" Margin="0,0,0,12">
                <StackPanel>
                    <TextBlock Text="Executable Paths" FontWeight="Bold" FontSize="14.5" Foreground="#0F172A" Margin="0,0,0,8"/>
                    <Label Content="Rclone Folder Path" Padding="0,2"/>
                    <Grid><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="80"/></Grid.ColumnDefinitions>
                        <TextBox Name="txtRc" Grid.Column="0" Height="30" VerticalContentAlignment="Center" Padding="6,2" />
                        <Button Name="btnBrowseRc" Grid.Column="1" Content="Browse" Margin="6,0,0,0" Height="30" Background="#E2E8F0" Foreground="#0F172A"/>
                    </Grid>
                    <Label Content="WinFSP Bin Path" Margin="0,10,0,2" Padding="0,2"/>
                    <Grid><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="80"/></Grid.ColumnDefinitions>
                        <TextBox Name="txtWf" Grid.Column="0" Height="30" VerticalContentAlignment="Center" Padding="6,2" />
                        <Button Name="btnBrowseWf" Grid.Column="1" Content="Browse" Margin="6,0,0,0" Height="30" Background="#E2E8F0" Foreground="#0F172A"/>
                    </Grid>
                </StackPanel>
            </Border>

            <Border Background="#FFFFFF" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="14" Margin="0,0,0,12">
                <StackPanel>
                    <TextBlock Text="Global Cache Settings" FontWeight="Bold" FontSize="14.5" Foreground="#0F172A" Margin="0,0,0,8"/>
                    <Label Content="Cache Directory" Padding="0,2" ToolTip="The local folder where files are temporarily stored during transfers. An SSD with plenty of free space is recommended." />
                    <Grid><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="80"/></Grid.ColumnDefinitions>
                        <TextBox Name="txtCacheDir" Grid.Column="0" Height="30" VerticalContentAlignment="Center" Padding="6,2" ToolTip="The local folder where files are temporarily stored during transfers. An SSD with plenty of free space is recommended." />
                        <Button Name="btnBrowseCache" Grid.Column="1" Content="Browse" Margin="6,0,0,0" Height="30" Background="#E2E8F0" Foreground="#0F172A"/>
                    </Grid>
                    <Grid Margin="0,10,0,0"><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="15"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                        <StackPanel Grid.Column="0">
                            <Label Content="Max Cache Storage Size (GB)" Padding="0,2" ToolTip="The maximum amount of local disk space Rclone will use for caching files." />
                            <TextBox Name="txtCacheSize" Height="30" VerticalContentAlignment="Center" Padding="6,2" ToolTip="The maximum amount of local disk space Rclone will use for caching files." />
                        </StackPanel>
                        <StackPanel Grid.Column="2">
                            <Label Content="Cache TTL (Hours)" Padding="0,2" ToolTip="How long (in hours) an inactive file stays in the local cache before being deleted." />
                            <TextBox Name="txtCacheAge" Height="30" VerticalContentAlignment="Center" Padding="6,2" ToolTip="How long (in hours) an inactive file stays in the local cache before being deleted." />
                        </StackPanel>
                    </Grid>
                </StackPanel>
            </Border>

            <Border Background="#FFFFFF" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="14" Margin="0,0,0,12">
                <StackPanel>
                    <TextBlock Text="Transfer &amp; Network Performance" FontWeight="Bold" FontSize="14.5" Foreground="#0F172A" Margin="0,0,0,8"/>
                    <Grid><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="15"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                        <StackPanel Grid.Column="0">
                            <Label Content="Parallel Files (--transfers)" Padding="0,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: Maximum number of separate files uploaded or downloaded at the same time (default: 8).&#10;Higher value: Faster when transferring many small files concurrently, but uses more RAM and network bandwidth.&#10;Lower value: Gentler on slow/shared connections and prevents timeouts on congested links.&#10;Example: Set 16-32 on fast connections with lots of small CSV/JSON files; lower to 2-4 on slow VPNs." />
                            <TextBox Name="txtTransfers" Height="30" VerticalContentAlignment="Center" Padding="6,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: Maximum number of separate files uploaded or downloaded at the same time (default: 8).&#10;Higher value: Faster when transferring many small files concurrently, but uses more RAM and network bandwidth.&#10;Lower value: Gentler on slow/shared connections and prevents timeouts on congested links.&#10;Example: Set 16-32 on fast connections with lots of small CSV/JSON files; lower to 2-4 on slow VPNs." />
                        </StackPanel>
                        <StackPanel Grid.Column="2">
                            <Label Content="Metadata Checkers" Padding="0,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: Number of parallel workers scanning folder listings and file metadata (default: 16).&#10;Higher value: Speeds up directory scans on buckets with thousands of files, but increases GCS API calls and CPU usage.&#10;Lower value: Reduces API burst load and memory on slower PCs.&#10;Example: Use 16-32 for large folder trees; lower to 4-8 if hitting network or API rate limits." />
                            <TextBox Name="txtCheckers" Height="30" VerticalContentAlignment="Center" Padding="6,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: Number of parallel workers scanning folder listings and file metadata (default: 16).&#10;Higher value: Speeds up directory scans on buckets with thousands of files, but increases GCS API calls and CPU usage.&#10;Lower value: Reduces API burst load and memory on slower PCs.&#10;Example: Use 16-32 for large folder trees; lower to 4-8 if hitting network or API rate limits." />
                        </StackPanel>
                    </Grid>
                    <Grid Margin="0,10,0,0"><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="15"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                        <StackPanel Grid.Column="0">
                            <Label Content="Buffer per Open File (MB)" Padding="0,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: In-memory RAM read buffer allocated per open file (default: 64 MB).&#10;Higher value: Smooths out sequential streaming of huge video/archive files, at the cost of higher RAM usage (Buffer x open files).&#10;Lower value: Saves RAM and reduces startup overhead when apps open hundreds of small files at once.&#10;Example: Set 32-64 MB for large sequential reads; lower to 8-16 MB when opening many small files or on low-RAM PCs." />
                            <TextBox Name="txtBufferMb" Height="30" VerticalContentAlignment="Center" Padding="6,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: In-memory RAM read buffer allocated per open file (default: 64 MB).&#10;Higher value: Smooths out sequential streaming of huge video/archive files, at the cost of higher RAM usage (Buffer x open files).&#10;Lower value: Saves RAM and reduces startup overhead when apps open hundreds of small files at once.&#10;Example: Set 32-64 MB for large sequential reads; lower to 8-16 MB when opening many small files or on low-RAM PCs." />
                        </StackPanel>
                        <StackPanel Grid.Column="2">
                            <Label Content="Read Ahead (MB)" Padding="0,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: Extra data Rclone proactively downloads ahead of your current read position into the VFS cache (default: 256 MB).&#10;Higher value: Great for continuous sequential playback (watching a video from start to finish), but wastes bandwidth/time if you only jump around or read headers.&#10;Lower value: Much faster for random seeking, scrubbing, and MP4 header preloading because Rclone won't over-fetch unused video data.&#10;Example: Set 64-256 MB for sequential playback; lower to 0-16 MB for random seeking or metadata/header preloading." />
                            <TextBox Name="txtReadAheadMb" Height="30" VerticalContentAlignment="Center" Padding="6,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: Extra data Rclone proactively downloads ahead of your current read position into the VFS cache (default: 256 MB).&#10;Higher value: Great for continuous sequential playback (watching a video from start to finish), but wastes bandwidth/time if you only jump around or read headers.&#10;Lower value: Much faster for random seeking, scrubbing, and MP4 header preloading because Rclone won't over-fetch unused video data.&#10;Example: Set 64-256 MB for sequential playback; lower to 0-16 MB for random seeking or metadata/header preloading." />
                        </StackPanel>
                    </Grid>
                    <Grid Margin="0,10,0,0"><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="15"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                        <StackPanel Grid.Column="0">
                            <Label Content="Streams per Large File (1 - 12)" Padding="0,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: Number of parallel HTTP range streams used to download a single large file >= 64 MB (default: 8).&#10;Higher value: Maximizes throughput for single multi-GB files on fast gigabit links, but can saturate slower links or trigger throttling when many files open at once.&#10;Lower value: More stable when opening dozens of files concurrently or over VPNs.&#10;Example: Set 8-12 for single huge file downloads on fast networks; lower to 2-4 for multi-file scrubbing or VPNs." />
                            <Grid Height="30">
                                <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                                <Slider Name="sldMtStreams" Grid.Column="0" Minimum="1" Maximum="12" TickFrequency="1" IsSnapToTickEnabled="True" VerticalAlignment="Center" ToolTipService.ShowDuration="30000" ToolTip="What it does: Number of parallel HTTP range streams used to download a single large file >= 64 MB (default: 8).&#10;Higher value: Maximizes throughput for single multi-GB files on fast gigabit links, but can saturate slower links or trigger throttling when many files open at once.&#10;Lower value: More stable when opening dozens of files concurrently or over VPNs.&#10;Example: Set 8-12 for single huge file downloads on fast networks; lower to 2-4 for multi-file scrubbing or VPNs." />
                                <Border Grid.Column="1" Background="#DBEAFE" CornerRadius="6" Padding="8,3" Margin="10,0,0,0" MinWidth="36" VerticalAlignment="Center">
                                    <TextBlock Name="txtMtStreamsVal" Text="8" FontWeight="Bold" Foreground="#1E40AF" HorizontalAlignment="Center"/>
                                </Border>
                            </Grid>
                        </StackPanel>
                        <StackPanel Grid.Column="2">
                            <Label Content="Read Chunk Size (MB)" Padding="0,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: Size of each HTTP range request Rclone fetches from GCS when reading a file (default: 64 MB).&#10;Higher value: Fewer HTTP requests and higher raw throughput for large sequential downloads, but slow/wasteful when an app only reads a tiny header or seeks randomly.&#10;Lower value: Snappier file opens, timeline scrubbing, and MP4 header preloading because each seek fetches less unused data.&#10;Example: Set 16-64 MB for bulk large-file copies; lower to 1-4 MB for video scrubbing or header preloading." />
                            <TextBox Name="txtChunkMb" Height="30" VerticalContentAlignment="Center" Padding="6,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: Size of each HTTP range request Rclone fetches from GCS when reading a file (default: 64 MB).&#10;Higher value: Fewer HTTP requests and higher raw throughput for large sequential downloads, but slow/wasteful when an app only reads a tiny header or seeks randomly.&#10;Lower value: Snappier file opens, timeline scrubbing, and MP4 header preloading because each seek fetches less unused data.&#10;Example: Set 16-64 MB for bulk large-file copies; lower to 1-4 MB for video scrubbing or header preloading." />
                        </StackPanel>
                    </Grid>
                    <CheckBox Name="chkDefaultHttp11" Content="Force HTTP/1.1 (Disable HTTP/2) for all drives" FontWeight="SemiBold" Foreground="#334155" Margin="0,12,0,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: Forces Rclone to use older HTTP/1.1 (--disable-http2) instead of HTTP/2.&#10;Pros: Works around broken corporate proxies, firewalls, or VPNs that stall or drop HTTP/2 streams.&#10;Cons: Disables request multiplexing, making small-file reads and concurrent metadata requests noticeably slower.&#10;When to use: ONLY if you experience unexplained connection drops or stalls behind a strict proxy. Leave UNCHECKED on normal networks." />
                    <CheckBox Name="chkNetworkMode" Content="Mount as Network Drive (--network-mode)" FontWeight="SemiBold" Foreground="#334155" Margin="0,8,0,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: Registers the mounted bucket as a Windows Network Drive instead of a local fixed disk.&#10;Pros: Stops Windows Search indexing, thumbnail pre-scanning, and local-disk Explorer delays.&#10;Cons: Requires a healthy WinFsp.Np network provider in Windows Registry (auto-checked on Save) and some legacy tools only accept local fixed disks.&#10;When to use: Recommended for daily File Explorer and media/dataset browsing. Uncheck if a specific app refuses network drives." />
                </StackPanel>
            </Border>

            <Border Background="#FFFFFF" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="14" Margin="0,0,0,14">
                <StackPanel>
                    <TextBlock Text="Read Optimization" FontWeight="Bold" FontSize="14.5" Foreground="#0F172A" Margin="0,0,0,8"/>
                    <Grid><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="15"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                        <StackPanel Grid.Column="0">
                            <Label Content="Directory Cache Time (Minutes)" Padding="0,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: How long folder listings stay cached in Rclone's RAM before re-fetching from GCS (default: 5 min; 0 = 15s fallback).&#10;Higher value: Much faster repeated folder scans and app startups, but new files uploaded externally in GCS Console won't appear until the timer expires.&#10;Lower value: Sees external cloud changes quickly, at the cost of more GCS list API calls.&#10;Example: Set 30-60 min for static datasets (e.g., FishVue); lower to 0-1 min if teammates upload files continuously." />
                            <TextBox Name="txtDirCacheMin" Height="30" VerticalContentAlignment="Center" Padding="6,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: How long folder listings stay cached in Rclone's RAM before re-fetching from GCS (default: 5 min; 0 = 15s fallback).&#10;Higher value: Much faster repeated folder scans and app startups, but new files uploaded externally in GCS Console won't appear until the timer expires.&#10;Lower value: Sees external cloud changes quickly, at the cost of more GCS list API calls.&#10;Example: Set 30-60 min for static datasets (e.g., FishVue); lower to 0-1 min if teammates upload files continuously." />
                        </StackPanel>
                        <StackPanel Grid.Column="2">
                            <Label Content="Attribute Timeout (Seconds)" Padding="0,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: How long Windows/WinFsp caches file attributes (size, timestamps) in OS memory before asking Rclone again (default: 10s).&#10;Higher value: Dramatically speeds up apps that stat/touch the same files repeatedly during loading, but external edits take longer to reflect.&#10;Lower value: Keeps file sizes/dates fresh for actively changing files, with higher WinFsp call overhead.&#10;Example: Set 300-3600s for read-heavy analysis tools; keep at 5-10s for shared write folders." />
                            <TextBox Name="txtAttrTimeoutSec" Height="30" VerticalContentAlignment="Center" Padding="6,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: How long Windows/WinFsp caches file attributes (size, timestamps) in OS memory before asking Rclone again (default: 10s).&#10;Higher value: Dramatically speeds up apps that stat/touch the same files repeatedly during loading, but external edits take longer to reflect.&#10;Lower value: Keeps file sizes/dates fresh for actively changing files, with higher WinFsp call overhead.&#10;Example: Set 300-3600s for read-heavy analysis tools; keep at 5-10s for shared write folders." />
                        </StackPanel>
                    </Grid>
                    <Grid Margin="0,10,0,0"><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="15"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                        <CheckBox Name="chkFastFingerprint" Grid.Column="0" Content="Fast Fingerprint" FontWeight="SemiBold" Foreground="#334155" Margin="0,6,0,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: Validates cached files using size + modtime instead of computing a full hash.&#10;Pros: Instant cache validation on large files. Cons: Won't detect rare silent edits that keep the exact same byte size and timestamp.&#10;When to use: Leave CHECKED for almost all workflows; uncheck only if files are overwritten in-place with identical size." />
                        <CheckBox Name="chkNoChecksum" Grid.Column="2" Content="Skip Checksum (No Checksum)" FontWeight="SemiBold" Foreground="#334155" Margin="0,6,0,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: Skips MD5 hash verification during reads and uploads.&#10;Pros: Saves CPU and speeds up small/bulk transfers. Cons: Relies on TLS/HTTPS transport integrity without an extra end-to-end MD5 check.&#10;When to use: Check for faster read-heavy/streaming mounts; uncheck for strict archival/compliance uploads." />
                    </Grid>
                    <CheckBox Name="chkNoModtime" Content="Skip Modification Times (No Modtime)" FontWeight="SemiBold" Foreground="#334155" Margin="0,8,0,2" ToolTipService.ShowDuration="30000" ToolTip="What it does: Skips reading and writing custom GCS modification-time metadata.&#10;Pros: Faster directory listings and uploads (fewer metadata headers). Cons: Files show GCS object update time instead of original local timestamps.&#10;When to use: Check when timestamp precision isn't needed; uncheck if sync tools rely on exact original modified dates." />
                </StackPanel>
            </Border>

            <Button Name="btnSaveGlobal" Content="Save Settings" HorizontalAlignment="Right" Width="130" Height="36" Background="#3B82F6" Foreground="White" FontWeight="Bold" />
        </StackPanel></Border>
    </ScrollViewer>
</Window>
"@

$reader = (New-Object System.Xml.XmlNodeReader $xaml)
$window = [Windows.Markup.XamlReader]::Load($reader)
$global:WindowClosed = $false

# --- 7. Element Binding ---
$lstMounts = $window.FindName("lstMounts")
$txtEditorTitle = $window.FindName("txtEditorTitle")
$cmbBucket = $window.FindName("cmbBucket"); $txtProject = $window.FindName("txtProject"); $cmbDrive = $window.FindName("cmbDrive")
$chkAutoMount = $window.FindName("chkAutoMount")
$btnGlobalSet = $window.FindName("btnGlobalSet"); $btnDelete = $window.FindName("btnDelete")
$btnUserGuide = $window.FindName("btnUserGuide"); $btnQuickGuide = $window.FindName("btnQuickGuide")
$btnResetForm = $window.FindName("btnResetForm"); $btnFetchBuckets = $window.FindName("btnFetchBuckets")
$btnOpenDrive = $window.FindName("btnOpenDrive")
$btnPreloadFolders = $window.FindName("btnPreloadFolders")
$btnConnect = $window.FindName("btnConnect"); $btnDisconnect = $window.FindName("btnDisconnect"); $btnSaveMount = $window.FindName("btnSaveMount")

$btnSignIn = $window.FindName("btnSignIn")
$txtAuthStatus = $window.FindName("txtAuthStatus")
$pnlMountDetails = $window.FindName("pnlMountDetails")

# --- 8. System Tray Setup ---
$notifyIcon = New-Object System.Windows.Forms.NotifyIcon
if ($MyInvocation.MyCommand.Path -match "\.exe$") {
    $notifyIcon.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon($MyInvocation.MyCommand.Path)
} else {
    $notifyIcon.Icon = [System.Drawing.SystemIcons]::Application
}
$notifyIcon.Text = "GCS Bucket Mounting Tool"
$notifyIcon.Visible = $false

$contextMenu = New-Object System.Windows.Forms.ContextMenuStrip
$menuOpen = $contextMenu.Items.Add("Open Configuration")
$menuExit = $contextMenu.Items.Add("Exit Application")

$menuOpen.Add_Click({
    if ($global:WindowClosed) { return }
    $window.ShowInTaskbar = $true
    $window.WindowState = [System.Windows.WindowState]::Normal
    $notifyIcon.Visible = $false
})

$menuExit.Add_Click({
    $notifyIcon.Visible = $false
    if (-not $global:WindowClosed) { $window.Close() }
})
$notifyIcon.ContextMenuStrip = $contextMenu
$notifyIcon.Add_DoubleClick({
    if ($global:WindowClosed) { return }
    $window.ShowInTaskbar = $true
    $window.WindowState = [System.Windows.WindowState]::Normal
    $notifyIcon.Visible = $false
})
$window.Add_StateChanged({
    if ($window.WindowState -eq [System.Windows.WindowState]::Minimized) {
        $window.ShowInTaskbar = $true
    }
})
$window.Add_Closed({
    $global:WindowClosed = $true
    if ($global:HealthTimer) { try { $global:HealthTimer.Stop() } catch { } }
    Stop-AllConsoleFolderDeleteWatchers
    try {
        $notifyIcon.Visible = $false
        $notifyIcon.Dispose()
    } catch { }
})

# --- 9. UI Functions ---
function Update-StartupShortcut {
    $hasAuto = $false
    foreach ($m in $global:appConfig.Mounts) { if ($m.AutoMount -eq $true) { $hasAuto = $true; break } }
    
    if ($hasAuto) {
        $WshShell = New-Object -ComObject WScript.Shell
        $Shortcut = $WshShell.CreateShortcut($shortcutPath)
        
        $exeName = [System.IO.Path]::GetFileName([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName)
        if ($exeName -match "(?i)powershell") { $exeName = "GCS_Manager.exe" }
        
        $Shortcut.TargetPath = "C:\gcs-mount\$exeName"
        $Shortcut.Arguments = "-AutoMount"
        $Shortcut.WorkingDirectory = "C:\gcs-mount"
        
        $Shortcut.Save()
    } else {
        if (Test-Path $shortcutPath) { Remove-Item $shortcutPath -Force }
    }
}

function Update-Sidebar($PidMap = $null) {
    $activePids = if ($null -ne $PidMap) { $PidMap } else { Get-ActiveMountPidMap }
    $listData = @()
    foreach ($m in $global:appConfig.Mounts) {
        $isRunning = $null -ne (Get-MountPID $m.DriveLetter $activePids)
        $statusText = if ($isRunning) { "Mounted" } else { "Disconnected" }
        $statusBg = if ($isRunning) { "#065F46" } else { "#334155" }
        $statusFg = if ($isRunning) { "#6EE7B7" } else { "#CBD5E1" }
        $metaParts = @()
        if ($m.AutoMount) { $metaParts += "Auto" }
        $metaTag = $metaParts -join " · "

        $listData += [PSCustomObject]@{
            Id          = $m.Id
            DisplayName = "$($m.DriveLetter) $($m.BucketName)"
            Status      = $statusText
            StatusBg    = $statusBg
            StatusFg    = $statusFg
            MetaTag     = $metaTag
        }
    }
    $lstMounts.ItemsSource = $listData
    $lstMounts.Items.Refresh()
}

function Get-UsedDriveLetters {
    return @([System.IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.TrimEnd('\').ToUpperInvariant() })
}

function Reset-Editor {
    $global:CurrentEditId = "NEW"
    $txtEditorTitle.Text = "Connection Settings"
    $txtProject.Text = ""
    $cmbBucket.Text = ""
    $cmbBucket.ItemsSource = $null
    $chkAutoMount.IsChecked = $false
    
    $pnlMountDetails.IsEnabled = $global:IsAuthenticated
    
    $lstMounts.SelectedItem = $null
    $btnOpenDrive.IsEnabled = $false
    $btnPreloadFolders.IsEnabled = $false
    $btnConnect.IsEnabled = $false
    $btnDisconnect.IsEnabled = $false
    $btnDelete.IsEnabled = $false
    $btnSaveMount.Content = "Save and Mount"

    $existingDrives = Get-UsedDriveLetters
    $appDrives = @($global:appConfig.Mounts | ForEach-Object { $_.DriveLetter })
    $freeLetter = "X:"
    foreach ($ascii in 90..68) {
        $l = [char]$ascii + ":"
        if ($existingDrives -notcontains $l -and $appDrives -notcontains $l) { $freeLetter = $l; break }
    }
    
    $driveOptions = @()
    foreach ($ascii in 68..90) {
        $letter = [char]$ascii + ":"
        if ($existingDrives -notcontains $letter -and $appDrives -notcontains $letter) { $driveOptions += $letter }
    }
    if ($driveOptions -notcontains $freeLetter) { $driveOptions += $freeLetter }
    $cmbDrive.ItemsSource = $driveOptions | Sort-Object
    $cmbDrive.SelectedItem = $freeLetter
}

function Import-IntoEditor($MountId) {
    if (-not $MountId -or $MountId -eq "NEW") { 
        Reset-Editor
        return 
    }
    
    $m = $global:appConfig.Mounts | Where-Object { $_.Id -eq $MountId }
    if (-not $m) { return }

    $global:CurrentEditId = $m.Id
    $txtEditorTitle.Text = "Connection Settings - $($m.DriveLetter)"
    $btnDelete.IsEnabled = $true
    
    $cmbBucket.ItemsSource = $null
    $cmbBucket.Text = $m.BucketName; $txtProject.Text = $m.ProjectId; $chkAutoMount.IsChecked = [bool]$m.AutoMount

    $existingDrives = Get-UsedDriveLetters
    $appDrives = @($global:appConfig.Mounts | Where-Object { $_.Id -ne $m.Id } | ForEach-Object { $_.DriveLetter })
    $driveOptions = @()
    foreach ($ascii in 68..90) {
        $letter = [char]$ascii + ":"
        if (($existingDrives -notcontains $letter -and $appDrives -notcontains $letter) -or $letter -eq $m.DriveLetter) {
            $driveOptions += $letter
        }
    }
    $cmbDrive.ItemsSource = $driveOptions
    $cmbDrive.SelectedItem = $m.DriveLetter

    if (Get-MountPID $m.DriveLetter) {
        $btnSaveMount.Content = "Update and Restart Mount"
    } else {
        $btnSaveMount.Content = "Update and Mount"
    }
}

function Update-UIAuthState {
    $rCmd = Get-RcloneExe
    if (-not $rCmd) { return }

    $showRes = Invoke-SilentProcess $rCmd "config show gcs_base"
    if ($showRes.ExitCode -ne 0 -or $showRes.Output -notmatch "(?m)^\[gcs_base\]") { return }

    $global:IsAuthenticated = $true
    $emailText = "[OK] Authenticated Successfully"
    try {
        if ($showRes.Output -match "(?m)^token\s*=\s*(\{.*\})") {
            $tokenJson = $Matches[1].Trim() | ConvertFrom-Json
            if ($tokenJson.access_token) {
                $userInfo = Invoke-RestMethod -Uri "https://www.googleapis.com/oauth2/v1/userinfo?access_token=$($tokenJson.access_token)" -TimeoutSec 3 -ErrorAction Stop
                if ($userInfo.email) { $emailText = "[OK] Signed in as: $($userInfo.email)" }
            }
        }
    } catch { }

    $txtAuthStatus.Text = $emailText
    $txtAuthStatus.Foreground = "#10B981"
    $pnlMountDetails.IsEnabled = $true
    $btnSignIn.Content = "Re-Authenticate"
}

function Start-AsyncAuthCheck {
    $rCmd = Get-RcloneExe
    if (-not $rCmd) { return }

    $txtAuthStatus.Text = "Checking Google Cloud session..."
    $txtAuthStatus.Foreground = "#64748B"

    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($RcloneExe)
        $result = [PSCustomObject]@{ Authenticated = $false; StatusText = "" }
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $RcloneExe
            $psi.Arguments = "config show gcs_base"
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $proc = [System.Diagnostics.Process]::Start($psi)
            $out = $proc.StandardOutput.ReadToEnd()
            $proc.WaitForExit(5000) | Out-Null

            if ($proc.ExitCode -eq 0 -and $out -match "(?m)^\[gcs_base\]") {
                $result.Authenticated = $true
                $result.StatusText = "[OK] Authenticated Successfully"
                try {
                    if ($out -match "(?m)^token\s*=\s*(\{.*\})") {
                        $tokenJson = $Matches[1].Trim() | ConvertFrom-Json
                        if ($tokenJson.access_token) {
                            $userInfo = Invoke-RestMethod -Uri "https://www.googleapis.com/oauth2/v1/userinfo?access_token=$($tokenJson.access_token)" -TimeoutSec 3 -ErrorAction Stop
                            if ($userInfo.email) { $result.StatusText = "[OK] Signed in as: $($userInfo.email)" }
                        }
                    }
                } catch { }
            }
        } catch { }
        return $result
    }).AddArgument($rCmd)

    $handle = $ps.BeginInvoke()
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(100)
    $timer.Tag = [PSCustomObject]@{ PowerShell = $ps; Handle = $handle }
    $timer.Add_Tick({
        param($sender, $e)
        $ctx = $sender.Tag
        if ($ctx.Handle.IsCompleted -or $global:WindowClosed) {
            $sender.Stop()
            try {
                if (-not $global:WindowClosed) {
                    $res = $ctx.PowerShell.EndInvoke($ctx.Handle) | Select-Object -First 1
                    if ($res -and $res.Authenticated) {
                        $global:IsAuthenticated = $true
                        $txtAuthStatus.Text = $res.StatusText
                        $txtAuthStatus.Foreground = "#10B981"
                        $pnlMountDetails.IsEnabled = $true
                        $btnSignIn.Content = "Re-Authenticate"
                    } else {
                        $txtAuthStatus.Text = "[LOCKED] Form locked. Please sign in first."
                        $txtAuthStatus.Foreground = "#EF4444"
                    }
                }
            } catch {
                if (-not $global:WindowClosed) {
                    $txtAuthStatus.Text = "[LOCKED] Form locked. Please sign in first."
                    $txtAuthStatus.Foreground = "#EF4444"
                }
            } finally {
                try { $ctx.PowerShell.Dispose() } catch { }
            }
        }
    })
    $timer.Start()
}

# --- 10. Event Listeners ---

$btnSignIn.Add_Click({
    $btnSignIn.IsEnabled = $false
    $btnSignIn.Content = "Waiting for browser..."
    $txtAuthStatus.Text = "Please complete sign-in in your web browser."
    $txtAuthStatus.Foreground = "#F59E0B"
    [System.Windows.Forms.Application]::DoEvents()

    $rCmd = Get-RcloneExe
    if (-not $rCmd) {
        [System.Windows.MessageBox]::Show("Rclone not found. Please set the path in Settings.", "Error", 0, 16)
        $btnSignIn.IsEnabled = $true; $btnSignIn.Content = "Sign In to Google Cloud"
        $txtAuthStatus.Text = "[LOCKED] Form locked. Please sign in first."; $txtAuthStatus.Foreground = "#EF4444"
        return
    }

    # THE ZOMBIE KILLER: Terminate any stuck background rclone config processes holding port 53682
    $zombies = Get-CimInstance Win32_Process -Filter "Name='rclone.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match "config" }
    if ($zombies) {
        foreach ($z in $zombies) { Stop-Process -Id $z.ProcessId -Force -ErrorAction SilentlyContinue }
    }

    $global:IsAuthenticated = $false
    Invoke-SilentProcess $rCmd "config delete gcs_base" | Out-Null

    $authLogPath = "$configPath\auth_debug.log"
    if (Test-Path $authLogPath) { Remove-Item $authLogPath -Force -ErrorAction SilentlyContinue }

    # Launch natively. Because the zombie killer freed port 53682, the browser will launch perfectly.
    $customClientId = (Get-GlobalConfigValue "OAuthClientId").Trim()
    $customClientSecret = (Unprotect-OAuthSecret (Get-GlobalConfigValue "OAuthClientSecret")).Trim()
    $oauthArgs = ""
    $authLogLevel = "DEBUG"
    if (-not [string]::IsNullOrWhiteSpace($customClientId)) {
        $oauthArgs += " client_id `"$customClientId`""
    }
    if (-not [string]::IsNullOrWhiteSpace($customClientSecret)) {
        $oauthArgs += " client_secret `"$customClientSecret`""
        $authLogLevel = "INFO"
    }
    $authArgs = "config create gcs_base `"google cloud storage`"$oauthArgs config_is_local true --log-level $authLogLevel --log-file `"$authLogPath`""
    Start-Process -FilePath $rCmd -ArgumentList $authArgs -WindowStyle Normal -Wait

    Update-UIAuthState
    
    if (-not $global:IsAuthenticated) {
        $txtAuthStatus.Text = "[FAILED] Auth failed. Opening log file..."
        $txtAuthStatus.Foreground = "#EF4444"
        $btnSignIn.Content = "Sign In to Google Cloud"
        
        if (Test-Path $authLogPath) { Start-Process "notepad.exe" $authLogPath }
    }
    
    $btnSignIn.IsEnabled = $true
})


$lstMounts.Add_SelectionChanged({
    if ($lstMounts.SelectedItem) {
        $mId = $lstMounts.SelectedItem.Id
        $m = $global:appConfig.Mounts | Where-Object { $_.Id -eq $mId }
        
        if (Get-MountPID $m.DriveLetter) {
            $btnOpenDrive.IsEnabled = $true
            $btnPreloadFolders.IsEnabled = $true
            $btnConnect.IsEnabled = $false
            $btnDisconnect.IsEnabled = $true
        } else {
            $btnOpenDrive.IsEnabled = $false
            $btnPreloadFolders.IsEnabled = $false
            $btnConnect.IsEnabled = $true
            $btnDisconnect.IsEnabled = $false
        }
    } else {
        $btnOpenDrive.IsEnabled = $false
        $btnPreloadFolders.IsEnabled = $false
        $btnConnect.IsEnabled = $false
        $btnDisconnect.IsEnabled = $false
    }
})

$btnOpenDrive.Add_Click({
    if ($lstMounts.SelectedItem) {
        $m = $global:appConfig.Mounts | Where-Object { $_.Id -eq $lstMounts.SelectedItem.Id }
        if ($m -and (Get-MountPID $m.DriveLetter)) {
            $drivePath = "$($m.DriveLetter.TrimEnd(':')):\"
            Start-Process "explorer.exe" $drivePath
        }
    }
})

function Show-PreloadFoldersDialog($MountConfig) {
    $driveRoot = "$($MountConfig.DriveLetter.TrimEnd(':')):\"
    if (-not (Test-Path -LiteralPath $driveRoot)) {
        [System.Windows.MessageBox]::Show("Drive $($MountConfig.DriveLetter) is not currently accessible.", "Drive Unavailable", 0, 48) | Out-Null
        return
    }

    $cDir = Get-GlobalConfigValue "CacheDir"
    $cSizeGb = [int](Convert-ToPositiveIntegerText (Get-GlobalConfigValue "CacheMaxSize") "20" 1 1048576)
    $rcPort = Get-RcloneRcPort $MountConfig.DriveLetter

    [xml]$preloadXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Preload Folders to Local Cache - $($MountConfig.DriveLetter) ($($MountConfig.BucketName))"
        Width="620" Height="655" WindowStartupLocation="CenterOwner" ResizeMode="NoResize" Background="#F1F5F9" FontFamily="Segoe UI">
    <Grid Margin="18">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="110"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <Border Grid.Row="0" Background="#FFFFFF" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="12" Margin="0,0,0,10">
            <StackPanel>
                <TextBlock Text="Preload &amp; Cache Folders ($($MountConfig.DriveLetter) → $($MountConfig.BucketName))" FontWeight="Bold" FontSize="14.5" Foreground="#0F172A"/>
                <TextBlock Text="Warms directory listings and downloads files in the selected folders into local cache ($cDir, max $cSizeGb GB) using parallel streams." FontSize="12" Foreground="#475569" TextWrapping="Wrap" Margin="0,4,0,0"/>
            </StackPanel>
        </Border>

        <Grid Grid.Row="1" Margin="0,0,0,8">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <StackPanel Grid.Column="0" Orientation="Horizontal">
                <Button Name="btnAddPreloadFolder" Content="Add Folder..." Width="115" Height="30" Background="#0EA5E9" Foreground="White" FontWeight="SemiBold" Margin="0,0,8,0"/>
                <Button Name="btnRemovePreloadFolder" Content="Remove Selected" Width="120" Height="30" Background="#E2E8F0" Foreground="#0F172A" FontWeight="SemiBold" Margin="0,0,8,0"/>
                <Button Name="btnClearPreloadFolders" Content="Clear All" Width="80" Height="30" Background="#E2E8F0" Foreground="#0F172A" FontWeight="SemiBold"/>
            </StackPanel>
            <CheckBox Name="chkPreloadRecurse" Grid.Column="1" Content="Include subfolders" IsChecked="True" VerticalAlignment="Center" FontWeight="SemiBold" Foreground="#334155" ToolTip="Uncheck to cache only files directly inside the selected folder(s) without recursing into subfolders."/>
        </Grid>

        <Border Grid.Row="2" Background="#FFFFFF" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="6" Padding="4" Margin="0,0,0,10">
            <ListBox Name="lstPreloadFolders" BorderThickness="0" Background="Transparent" FontSize="12.5" Foreground="#1E293B" SelectionMode="Extended"/>
        </Border>

        <Grid Grid.Row="3" Margin="0,0,0,6">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <TextBlock Grid.Column="0" Text="Exclude Folders (Optional — skip specific subfolders)" VerticalAlignment="Center" FontWeight="SemiBold" FontSize="12.5" Foreground="#334155"/>
            <StackPanel Grid.Column="1" Orientation="Horizontal">
                <Button Name="btnAddExcludeFolder" Content="Add Exclude..." Width="105" Height="26" Background="#F59E0B" Foreground="White" FontWeight="SemiBold" Margin="0,0,6,0"/>
                <Button Name="btnRemoveExcludeFolder" Content="Remove" Width="70" Height="26" Background="#E2E8F0" Foreground="#0F172A" FontWeight="SemiBold" Margin="0,0,6,0"/>
                <Button Name="btnClearExcludeFolders" Content="Clear" Width="56" Height="26" Background="#E2E8F0" Foreground="#0F172A" FontWeight="SemiBold"/>
            </StackPanel>
        </Grid>

        <Border Grid.Row="4" Background="#FFFFFF" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="6" Padding="4" Margin="0,0,0,10">
            <ListBox Name="lstExcludeFolders" BorderThickness="0" Background="Transparent" FontSize="12" Foreground="#475569" SelectionMode="Extended"/>
        </Border>

        <StackPanel Grid.Row="5" Margin="0,0,0,12">
            <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                <TextBlock Text="Max File Size (MB):" VerticalAlignment="Center" FontWeight="SemiBold" FontSize="12.5" Foreground="#334155" Margin="0,0,8,0"/>
                <TextBox Name="txtPreloadMaxFileMb" Text="10" Width="68" Height="26" VerticalContentAlignment="Center" Padding="6,2" ToolTip="Skip individual files larger than this size in MB. Set 0 to cache all files regardless of size (use 10 MB to cache CSV/JSON metadata everywhere while skipping huge videos)."/>
                <TextBlock Text="(0 = All files; e.g., 10 caches metadata/CSVs &amp; skips huge videos)" VerticalAlignment="Center" FontSize="11.5" Foreground="#64748B" Margin="8,0,0,0"/>
            </StackPanel>
            <CheckBox Name="chkPreloadMp4Headers" Content="Preload MP4 headers (smart 64 KB head/tail of skipped .mp4 files)" IsChecked="True" FontWeight="SemiBold" FontSize="12" Foreground="#334155" Margin="0,0,0,10" ToolTip="For .mp4 files larger than Max File Size, reads the first 64 KB and only reads the trailing 64 KB if the MP4 moov atom is not at the start. Already-cached files are skipped automatically."/>
            <ProgressBar Name="prgPreload" Height="16" Minimum="0" Maximum="100" Value="0" Foreground="#0EA5E9" Background="#E2E8F0"/>
            <TextBlock Name="txtPreloadStatus" Text="Add one or more folders from $($MountConfig.DriveLetter) and click Start Preload." FontSize="12" FontWeight="SemiBold" Foreground="#1E293B" Margin="0,6,0,0" TextTrimming="CharacterEllipsis"/>
            <TextBlock Name="txtPreloadDetail" Text="Selections are saved automatically for this drive until removed." FontSize="11.5" Foreground="#64748B" Margin="0,2,0,0" TextTrimming="CharacterEllipsis"/>
        </StackPanel>

        <StackPanel Grid.Row="6" Orientation="Horizontal" HorizontalAlignment="Right">
            <Button Name="btnStartPreload" Content="Start Preload" Width="130" Height="34" Background="#10B981" Foreground="White" FontWeight="Bold" Margin="0,0,8,0"/>
            <Button Name="btnClosePreload" Content="Close" Width="100" Height="34" Background="#475569" Foreground="White" FontWeight="SemiBold"/>
        </StackPanel>
    </Grid>
</Window>
"@

    $pReader = New-Object System.Xml.XmlNodeReader $preloadXaml
    $pWin = [Windows.Markup.XamlReader]::Load($pReader)
    $pWin.Owner = $window

    $btnAddFolder = $pWin.FindName("btnAddPreloadFolder")
    $btnRemoveFolder = $pWin.FindName("btnRemovePreloadFolder")
    $btnClearFolders = $pWin.FindName("btnClearPreloadFolders")
    $chkRecurse = $pWin.FindName("chkPreloadRecurse")
    $lstFolders = $pWin.FindName("lstPreloadFolders")
    $btnAddExclude = $pWin.FindName("btnAddExcludeFolder")
    $btnRemoveExclude = $pWin.FindName("btnRemoveExcludeFolder")
    $btnClearExclude = $pWin.FindName("btnClearExcludeFolders")
    $lstExcludes = $pWin.FindName("lstExcludeFolders")
    $txtMaxFileMb = $pWin.FindName("txtPreloadMaxFileMb")
    $chkMp4Headers = $pWin.FindName("chkPreloadMp4Headers")
    $prgPreload = $pWin.FindName("prgPreload")
    $txtStatus = $pWin.FindName("txtPreloadStatus")
    $txtDetail = $pWin.FindName("txtPreloadDetail")
    $btnStart = $pWin.FindName("btnStartPreload")
    $btnClose = $pWin.FindName("btnClosePreload")

    $script:preloadTimer = $null
    $script:preloadSync = $null
    $script:preloadPool = $null
    $script:preloadScanPs = $null
    $script:preloadScanAsync = $null
    $script:preloadWorkerHandles = $null
    $script:preloadDownloadSw = $null

    $savePreloadSelection = {
        $cfgObj = [PSCustomObject]@{
            Folders           = @($lstFolders.Items | ForEach-Object { [string]$_ })
            ExcludeFolders    = @($lstExcludes.Items | ForEach-Object { [string]$_ })
            IncludeSubfolders = [bool]$chkRecurse.IsChecked
            MaxFileMb         = (Convert-ToPositiveIntegerText $txtMaxFileMb.Text "10" 0 1048576)
            PreloadMp4Headers = [bool]$chkMp4Headers.IsChecked
        }
        $MountConfig | Add-Member -NotePropertyName PreloadConfig -NotePropertyValue $cfgObj -Force
        Save-Config
    }

    if ($null -ne $MountConfig.PSObject.Properties['PreloadConfig'] -and $null -ne $MountConfig.PreloadConfig) {
        $savedPreload = $MountConfig.PreloadConfig
        if ($null -ne $savedPreload.PSObject.Properties['Folders']) {
            foreach ($sf in @($savedPreload.Folders)) {
                if (-not [string]::IsNullOrWhiteSpace([string]$sf)) { $lstFolders.Items.Add([string]$sf) | Out-Null }
            }
        }
        if ($null -ne $savedPreload.PSObject.Properties['ExcludeFolders']) {
            foreach ($ef in @($savedPreload.ExcludeFolders)) {
                if (-not [string]::IsNullOrWhiteSpace([string]$ef)) { $lstExcludes.Items.Add([string]$ef) | Out-Null }
            }
        }
        if ($null -ne $savedPreload.PSObject.Properties['IncludeSubfolders']) {
            $chkRecurse.IsChecked = [bool]$savedPreload.IncludeSubfolders
        }
        if ($null -ne $savedPreload.PSObject.Properties['MaxFileMb']) {
            $txtMaxFileMb.Text = (Convert-ToPositiveIntegerText ([string]$savedPreload.MaxFileMb) "10" 0 1048576)
        }
        if ($null -ne $savedPreload.PSObject.Properties['PreloadMp4Headers']) {
            $chkMp4Headers.IsChecked = [bool]$savedPreload.PreloadMp4Headers
        }
        if ($lstFolders.Items.Count -gt 0) {
            $txtStatus.Text = "Restored $($lstFolders.Items.Count) saved folder(s). Click Start Preload to refresh & cache."
        }
    }

    $btnAddFolder.Add_Click({
        $fbd = New-Object System.Windows.Forms.FolderBrowserDialog
        $fbd.Description = "Select a folder on $($MountConfig.DriveLetter) to preload into local cache"
        $fbd.SelectedPath = $driveRoot
        $fbd.ShowNewFolderButton = $false
        if ($fbd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $chosen = $fbd.SelectedPath.Trim()
            if (-not $chosen.StartsWith($driveRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                [System.Windows.MessageBox]::Show("Please select a folder inside $($MountConfig.DriveLetter) ($driveRoot).", "Invalid Folder", 0, 48) | Out-Null
                return
            }
            if (-not ($lstFolders.Items -contains $chosen)) {
                $lstFolders.Items.Add($chosen) | Out-Null
                & $savePreloadSelection
            }
        }
    })

    $btnRemoveFolder.Add_Click({
        $selected = @($lstFolders.SelectedItems)
        foreach ($item in $selected) { $lstFolders.Items.Remove($item) }
        & $savePreloadSelection
    })

    $btnClearFolders.Add_Click({ $lstFolders.Items.Clear(); & $savePreloadSelection })

    $btnAddExclude.Add_Click({
        $fbd = New-Object System.Windows.Forms.FolderBrowserDialog
        $fbd.Description = "Select a subfolder on $($MountConfig.DriveLetter) to exclude from preloading"
        $fbd.SelectedPath = if ($lstFolders.Items.Count -gt 0) { [string]$lstFolders.Items[0] } else { $driveRoot }
        $fbd.ShowNewFolderButton = $false
        if ($fbd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $chosen = $fbd.SelectedPath.Trim()
            if (-not $chosen.StartsWith($driveRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                [System.Windows.MessageBox]::Show("Please select a folder inside $($MountConfig.DriveLetter) ($driveRoot).", "Invalid Folder", 0, 48) | Out-Null
                return
            }
            if (-not ($lstExcludes.Items -contains $chosen)) {
                $lstExcludes.Items.Add($chosen) | Out-Null
                & $savePreloadSelection
            }
        }
    })

    $btnRemoveExclude.Add_Click({
        $selected = @($lstExcludes.SelectedItems)
        foreach ($item in $selected) { $lstExcludes.Items.Remove($item) }
        & $savePreloadSelection
    })

    $btnClearExclude.Add_Click({ $lstExcludes.Items.Clear(); & $savePreloadSelection })

    $setPreloadControlsEnabled = {
        param([bool]$Enabled)
        $btnStart.IsEnabled = $Enabled
        $btnAddFolder.IsEnabled = $Enabled
        $btnRemoveFolder.IsEnabled = $Enabled
        $btnClearFolders.IsEnabled = $Enabled
        $chkRecurse.IsEnabled = $Enabled
        $btnAddExclude.IsEnabled = $Enabled
        $btnRemoveExclude.IsEnabled = $Enabled
        $btnClearExclude.IsEnabled = $Enabled
        $txtMaxFileMb.IsEnabled = $Enabled
        $chkMp4Headers.IsEnabled = $Enabled
    }

    $formatByteSize = {
        param([long]$Bytes)
        if ($Bytes -ge 1GB) { return "$([math]::Round($Bytes / 1GB, 2)) GB" }
        if ($Bytes -ge 1MB) { return "$([math]::Round($Bytes / 1MB, 2)) MB" }
        if ($Bytes -ge 1KB) { return "$([math]::Round($Bytes / 1KB, 1)) KB" }
        return "$Bytes B"
    }

    $stopPreloadWorker = {
        if ($script:preloadSync) { $script:preloadSync.CancelRequested = $true }
        if ($script:preloadTimer) { $script:preloadTimer.Stop(); $script:preloadTimer = $null }
        if ($script:preloadScanPs) {
            try { $script:preloadScanPs.Stop(); $script:preloadScanPs.Dispose() } catch { }
            $script:preloadScanPs = $null
            $script:preloadScanAsync = $null
        }
        if ($script:preloadWorkerHandles) {
            foreach ($h in $script:preloadWorkerHandles) {
                try { $h.PS.Stop(); $h.PS.Dispose() } catch { }
            }
            $script:preloadWorkerHandles = $null
        }
        if ($script:preloadPool) {
            try { $script:preloadPool.Close(); $script:preloadPool.Dispose() } catch { }
            $script:preloadPool = $null
        }
    }

    $btnClose.Add_Click({
        if ($script:preloadSync -and (-not $script:preloadSync.IsDone)) {
            $script:preloadSync.CancelRequested = $true
            $btnClose.IsEnabled = $false
            $txtStatus.Text = "Canceling preload..."
        } else {
            & $savePreloadSelection
            $pWin.Close()
        }
    })

    $pWin.Add_Closing({
        & $savePreloadSelection
        & $stopPreloadWorker
    })

    $btnStart.Add_Click({
        if ($lstFolders.Items.Count -eq 0) {
            [System.Windows.MessageBox]::Show("Please add at least one folder to preload.", "No Folders Selected", 0, 48) | Out-Null
            return
        }

        & $savePreloadSelection

        $selectedFolders = @($lstFolders.Items | ForEach-Object { [string]$_ })
        $excludePrefixes = @($lstExcludes.Items | ForEach-Object { ([string]$_).TrimEnd('\') + '\' })
        $includeSubfolders = [bool]$chkRecurse.IsChecked
        $maxFileMb = [int](Convert-ToPositiveIntegerText $txtMaxFileMb.Text "10" 0 1048576)
        $script:preloadMaxFileMb = $maxFileMb
        $txtMaxFileMb.Text = "$maxFileMb"
        [long]$maxFileBytes = if ($maxFileMb -gt 0) { [long]$maxFileMb * 1MB } else { 0 }
        $preloadMp4Headers = [bool]$chkMp4Headers.IsChecked

        & $setPreloadControlsEnabled $false
        $btnClose.IsEnabled = $true
        $btnClose.Content = "Cancel"
        $prgPreload.IsIndeterminate = $true
        $prgPreload.Value = 0
        $txtStatus.Text = "[1/3] Warming directory listings (vfs/refresh)..."
        $txtDetail.Text = "Starting background scan..."

        $script:preloadSync = [hashtable]::Synchronized(@{
            Phase           = "Refresh"
            RefreshIndex    = 0
            RefreshTotal    = $selectedFolders.Count
            ScannedFiles    = 0
            FullFiles       = 0
            Mp4Headers      = 0
            AlreadyCached   = 0
            SkippedLarge    = 0
            TotalFiles      = 0
            TotalBytes      = [long]0
            CompletedFiles  = 0
            CompletedBytes  = [long]0
            FailedFiles     = 0
            CurrentItem     = ""
            Jobs            = $null
            CancelRequested = $false
            IsDone          = $false
        })
        $script:preloadDownloadSw = [System.Diagnostics.Stopwatch]::StartNew()

        $scanScript = {
            param($Folders, $ExcludePrefixes, $IncludeSubfolders, $MaxFileBytes, $PreloadMp4Headers, $DriveRoot, $RcPort, $Sync)
            $recurseParam = if ($IncludeSubfolders) { "true" } else { "false" }
            $idx = 0
            foreach ($folder in $Folders) {
                if ($Sync.CancelRequested) { break }
                $idx++
                [System.Threading.Monitor]::Enter($Sync.SyncRoot)
                try {
                    $Sync["Phase"] = "Refresh"
                    $Sync["RefreshIndex"] = $idx
                    $Sync["CurrentItem"] = $folder
                } finally { [System.Threading.Monitor]::Exit($Sync.SyncRoot) }

                $relPath = $folder.Substring($DriveRoot.Length).Replace('\', '/').Trim('/')
                try {
                    $refreshUri = if ([string]::IsNullOrWhiteSpace($relPath)) {
                        "http://127.0.0.1:$RcPort/vfs/refresh?recursive=$recurseParam"
                    } else {
                        "http://127.0.0.1:$RcPort/vfs/refresh?dir=$([uri]::EscapeDataString($relPath))&recursive=$recurseParam"
                    }
                    Invoke-RestMethod -Uri $refreshUri -Method Post -TimeoutSec 30 -ErrorAction Stop | Out-Null
                } catch { }
            }

            [System.Threading.Monitor]::Enter($Sync.SyncRoot)
            try { $Sync["Phase"] = "Scan" } finally { [System.Threading.Monitor]::Exit($Sync.SyncRoot) }

            $diskCacheRoot = ""
            try {
                $vfsStats = Invoke-RestMethod -Uri "http://127.0.0.1:$RcPort/vfs/stats" -Method Post -TimeoutSec 3 -ErrorAction Stop
                if ($vfsStats -and $vfsStats.diskCache -and $vfsStats.diskCache.path) {
                    $diskCacheRoot = ([string]$vfsStats.diskCache.path -replace '^\\\\\?\\', '').TrimEnd('\')
                }
            } catch { }

            $fileMap = @{}
            $jobsList = New-Object System.Collections.Generic.List[object]
            foreach ($folder in $Folders) {
                if ($Sync.CancelRequested) { break }
                try {
                    $filesFound = if ($IncludeSubfolders) {
                        Get-ChildItem -LiteralPath $folder -File -Recurse -ErrorAction SilentlyContinue
                    } else {
                        Get-ChildItem -LiteralPath $folder -File -ErrorAction SilentlyContinue
                    }
                    foreach ($f in $filesFound) {
                        if ($Sync.CancelRequested) { break }
                        $isExcluded = $false
                        foreach ($exPrefix in $ExcludePrefixes) {
                            if ($f.FullName.StartsWith($exPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                                $isExcluded = $true
                                break
                            }
                        }
                        if (-not $isExcluded -and -not $fileMap.ContainsKey($f.FullName)) {
                            $fileMap[$f.FullName] = $true

                            $isAlreadyCached = $false
                            if ($diskCacheRoot) {
                                $relWinPath = $f.FullName.Substring($DriveRoot.Length).TrimStart('\')
                                if ([System.IO.File]::Exists((Join-Path $diskCacheRoot $relWinPath))) {
                                    $isAlreadyCached = $true
                                }
                            }

                            $addMode = $null
                            [long]$expBytes = 0
                            if (-not $isAlreadyCached) {
                                if ($MaxFileBytes -gt 0 -and ([long]$f.Length -gt $MaxFileBytes)) {
                                    if ($PreloadMp4Headers -and ($f.Extension -ieq ".mp4")) {
                                        $addMode = "Header"
                                        $expBytes = [Math]::Min([long]$f.Length, [long]131072)
                                    }
                                } else {
                                    $addMode = "Full"
                                    $expBytes = [long]$f.Length
                                }
                            }

                            if ($addMode) {
                                $jobsList.Add([PSCustomObject]@{ Path = $f.FullName; Mode = $addMode; ExpectedBytes = $expBytes })
                            }

                            [System.Threading.Monitor]::Enter($Sync.SyncRoot)
                            try {
                                $Sync["ScannedFiles"] = [int]$Sync["ScannedFiles"] + 1
                                $Sync["CurrentItem"] = $f.Name
                                if ($isAlreadyCached) {
                                    $Sync["AlreadyCached"] = [int]$Sync["AlreadyCached"] + 1
                                } elseif ($addMode -eq "Full") {
                                    $Sync["FullFiles"] = [int]$Sync["FullFiles"] + 1
                                    $Sync["TotalBytes"] = [long]$Sync["TotalBytes"] + $expBytes
                                } elseif ($addMode -eq "Header") {
                                    $Sync["Mp4Headers"] = [int]$Sync["Mp4Headers"] + 1
                                    $Sync["TotalBytes"] = [long]$Sync["TotalBytes"] + $expBytes
                                } else {
                                    $Sync["SkippedLarge"] = [int]$Sync["SkippedLarge"] + 1
                                }
                            } finally { [System.Threading.Monitor]::Exit($Sync.SyncRoot) }
                        }
                    }
                } catch { }
            }

            [System.Threading.Monitor]::Enter($Sync.SyncRoot)
            try {
                $Sync["Jobs"] = $jobsList.ToArray()
                $Sync["TotalFiles"] = $jobsList.Count
            } finally { [System.Threading.Monitor]::Exit($Sync.SyncRoot) }
        }

        $script:preloadScanPs = [PowerShell]::Create()
        $script:preloadScanPs.AddScript($scanScript).
            AddArgument($selectedFolders).
            AddArgument($excludePrefixes).
            AddArgument($includeSubfolders).
            AddArgument($maxFileBytes).
            AddArgument($preloadMp4Headers).
            AddArgument($driveRoot).
            AddArgument($rcPort).
            AddArgument($script:preloadSync) | Out-Null
        $script:preloadScanAsync = $script:preloadScanPs.BeginInvoke()

        $script:preloadWorkerScript = {
            param($Queue, $Sync)
            $buf = New-Object byte[] 1048576
            $hdrBuf = New-Object byte[] 65536
            $job = $null
            while ((-not $Sync.CancelRequested) -and $Queue.TryDequeue([ref]$job)) {
                try {
                    [System.Threading.Monitor]::Enter($Sync.SyncRoot)
                    try { $Sync["CurrentItem"] = [System.IO.Path]::GetFileName($job.Path) } finally { [System.Threading.Monitor]::Exit($Sync.SyncRoot) }

                    $fs = [System.IO.File]::Open($job.Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                    try {
                        if ($job.Mode -eq "Header") {
                            [long]$hdrReadTotal = 0
                            $r1 = $fs.Read($hdrBuf, 0, $hdrBuf.Length)
                            if ($r1 -gt 0) { $hdrReadTotal += $r1 }
                            $hasMoovAtHead = ($r1 -ge 8) -and ([System.Text.Encoding]::ASCII.GetString($hdrBuf, 0, $r1).IndexOf("moov", [System.StringComparison]::Ordinal) -ge 0)
                            if ((-not $Sync.CancelRequested) -and (-not $hasMoovAtHead) -and ($fs.Length -gt $hdrBuf.Length)) {
                                [long]$tailPos = [Math]::Max([long]$hdrBuf.Length, $fs.Length - $hdrBuf.Length)
                                $fs.Seek($tailPos, [System.IO.SeekOrigin]::Begin) | Out-Null
                                $r2 = $fs.Read($hdrBuf, 0, $hdrBuf.Length)
                                if ($r2 -gt 0) { $hdrReadTotal += $r2 }
                            }
                            if ($hdrReadTotal -gt 0) {
                                [System.Threading.Monitor]::Enter($Sync.SyncRoot)
                                try { $Sync["CompletedBytes"] = [long]$Sync["CompletedBytes"] + $hdrReadTotal } finally { [System.Threading.Monitor]::Exit($Sync.SyncRoot) }
                            }
                        } else {
                            while (-not $Sync.CancelRequested) {
                                $read = $fs.Read($buf, 0, $buf.Length)
                                if ($read -le 0) { break }
                                [System.Threading.Monitor]::Enter($Sync.SyncRoot)
                                try { $Sync["CompletedBytes"] = [long]$Sync["CompletedBytes"] + [long]$read } finally { [System.Threading.Monitor]::Exit($Sync.SyncRoot) }
                            }
                        }
                    } finally {
                        $fs.Dispose()
                    }
                    [System.Threading.Monitor]::Enter($Sync.SyncRoot)
                    try { $Sync["CompletedFiles"] = [int]$Sync["CompletedFiles"] + 1 } finally { [System.Threading.Monitor]::Exit($Sync.SyncRoot) }
                } catch {
                    [System.Threading.Monitor]::Enter($Sync.SyncRoot)
                    try { $Sync["FailedFiles"] = [int]$Sync["FailedFiles"] + 1 } finally { [System.Threading.Monitor]::Exit($Sync.SyncRoot) }
                }
            }
        }

        $script:preloadTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:preloadTimer.Interval = [TimeSpan]::FromMilliseconds(150)
        $script:preloadTimer.Add_Tick({
            [System.Threading.Monitor]::Enter($script:preloadSync.SyncRoot)
            try {
                $phase = [string]$script:preloadSync["Phase"]
                $refIdx = [int]$script:preloadSync["RefreshIndex"]
                $refTot = [int]$script:preloadSync["RefreshTotal"]
                $scanned = [int]$script:preloadSync["ScannedFiles"]
                $fullCnt = [int]$script:preloadSync["FullFiles"]
                $mp4Cnt = [int]$script:preloadSync["Mp4Headers"]
                $cachedCnt = [int]$script:preloadSync["AlreadyCached"]
                $skipCnt = [int]$script:preloadSync["SkippedLarge"]
                $compFiles = [int]$script:preloadSync["CompletedFiles"]
                $failFiles = [int]$script:preloadSync["FailedFiles"]
                $compBytes = [long]$script:preloadSync["CompletedBytes"]
                $totFiles = [int]$script:preloadSync["TotalFiles"]
                $totBytes = [long]$script:preloadSync["TotalBytes"]
                $currItem = [string]$script:preloadSync["CurrentItem"]
                $isCanceled = [bool]$script:preloadSync["CancelRequested"]
            } finally {
                [System.Threading.Monitor]::Exit($script:preloadSync.SyncRoot)
            }

            $elapsedText = $script:preloadDownloadSw.Elapsed.ToString("mm\:ss")

            if ($phase -eq "Refresh" -or $phase -eq "Scan") {
                if ($script:preloadScanAsync -and $script:preloadScanAsync.IsCompleted) {
                    try { $script:preloadScanPs.EndInvoke($script:preloadScanAsync) | Out-Null } catch { }
                    try { $script:preloadScanPs.Dispose() } catch { }
                    $script:preloadScanPs = $null
                    $script:preloadScanAsync = $null

                    $prgPreload.IsIndeterminate = $false

                    if ($isCanceled) {
                        $script:preloadTimer.Stop()
                        $script:preloadSync.IsDone = $true
                        $txtStatus.Text = "Canceled during scan ($scanned files scanned)."
                        $txtDetail.Text = "Elapsed: $elapsedText"
                        & $setPreloadControlsEnabled $true
                        $btnClose.IsEnabled = $true
                        $btnClose.Content = "Close"
                        return
                    }

                    $allJobs = @($script:preloadSync["Jobs"])
                    $totFiles = $allJobs.Count
                    if ($totFiles -eq 0) {
                        $script:preloadTimer.Stop()
                        $script:preloadSync.IsDone = $true
                        $prgPreload.Value = 100
                        if ($cachedCnt -gt 0) {
                            $txtStatus.Text = "Already up to date: $cachedCnt file(s) already cached in $cDir."
                        } else {
                            $txtStatus.Text = "Directory listings warmed. No matching files found inside selected folder(s)."
                        }
                        $txtDetail.Text = "Scanned: $scanned | Already cached: $cachedCnt | Skipped (> $($script:preloadMaxFileMb) MB): $skipCnt | Elapsed: $elapsedText"
                        & $setPreloadControlsEnabled $true
                        $btnClose.IsEnabled = $true
                        $btnClose.Content = "Close"
                        return
                    }

                    if ($totBytes -gt ([long]$cSizeGb * 1GB)) {
                        $script:preloadTimer.Stop()
                        $totalGb = [math]::Round($totBytes / 1GB, 2)
                        $overChoice = [System.Windows.MessageBox]::Show(
                            "Selected folders contain $totFiles item(s) totaling $totalGb GB, which exceeds your Max Cache Storage Size ($cSizeGb GB).`n`nOlder cached files will be evicted automatically as space fills. Continue?",
                            "Cache Size Warning",
                            [System.Windows.MessageBoxButton]::YesNo,
                            [System.Windows.MessageBoxImage]::Warning
                        )
                        if ($overChoice -ne [System.Windows.MessageBoxResult]::Yes) {
                            $script:preloadSync.IsDone = $true
                            $txtStatus.Text = "Preload canceled before downloading."
                            $txtDetail.Text = "Elapsed: $elapsedText"
                            & $setPreloadControlsEnabled $true
                            $btnClose.IsEnabled = $true
                            $btnClose.Content = "Close"
                            return
                        }
                        $script:preloadTimer.Start()
                    }

                    $queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
                    foreach ($job in $allJobs) { $queue.Enqueue($job) }

                    $workerCount = [Math]::Min(32, [Math]::Max(1, $totFiles))
                    $script:preloadPool = [RunspaceFactory]::CreateRunspacePool(1, $workerCount)
                    $script:preloadPool.Open()

                    $script:preloadWorkerHandles = New-Object System.Collections.Generic.List[object]
                    for ($i = 0; $i -lt $workerCount; $i++) {
                        $ps = [PowerShell]::Create()
                        $ps.RunspacePool = $script:preloadPool
                        $ps.AddScript($script:preloadWorkerScript).AddArgument($queue).AddArgument($script:preloadSync) | Out-Null
                        $script:preloadWorkerHandles.Add([PSCustomObject]@{ PS = $ps; Async = $ps.BeginInvoke() })
                    }

                    $script:preloadDownloadSw.Restart()
                    [System.Threading.Monitor]::Enter($script:preloadSync.SyncRoot)
                    try { $script:preloadSync["Phase"] = "Download" } finally { [System.Threading.Monitor]::Exit($script:preloadSync.SyncRoot) }
                    $txtStatus.Text = "[3/3] Downloading 0 / $totFiles files (0%)..."
                    return
                }

                $scanSizeText = & $formatByteSize $totBytes
                if ($phase -eq "Refresh") {
                    $txtStatus.Text = "[1/3] Warming directory listing ($refIdx / $refTot)..."
                    $txtDetail.Text = "Folder: $currItem | Elapsed: $elapsedText"
                } else {
                    $txtStatus.Text = "[2/3] Scanning... Found $scanned ($fullCnt full, $mp4Cnt MP4 hdr, $cachedCnt cached, $skipCnt skipped) — $scanSizeText"
                    $txtDetail.Text = "Current: $currItem | Elapsed: $elapsedText"
                }
                return
            }

            $doneCount = $compFiles + $failFiles
            $pct = if ($totFiles -gt 0) { [int][Math]::Min(100, [Math]::Floor(($doneCount * 100.0) / $totFiles)) } else { 100 }
            $prgPreload.Value = $pct

            $doneSizeText = & $formatByteSize $compBytes
            $totalSizeText = & $formatByteSize $totBytes
            $elapsedSec = [Math]::Max(0.25, $script:preloadDownloadSw.Elapsed.TotalSeconds)
            $speedMbps = [math]::Round(($compBytes / 1MB) / $elapsedSec, 1)

            $detailParts = @()
            if ($mp4Cnt -gt 0) { $detailParts += "$mp4Cnt MP4 header(s)" }
            if ($cachedCnt -gt 0) { $detailParts += "$cachedCnt already cached" }
            if ($skipCnt -gt 0) { $detailParts += "$skipCnt large file(s) > $($script:preloadMaxFileMb) MB skipped" }
            $skipSuffix = if ($detailParts.Count -gt 0) { " ($($detailParts -join ', '))" } else { "" }

            $allCompleted = $true
            foreach ($h in $script:preloadWorkerHandles) {
                if (-not $h.Async.IsCompleted) { $allCompleted = $false; break }
            }

            if ($allCompleted) {
                $script:preloadTimer.Stop()
                $script:preloadSync.IsDone = $true
                foreach ($h in $script:preloadWorkerHandles) {
                    try { $h.PS.EndInvoke($h.Async) | Out-Null } catch { }
                    try { $h.PS.Dispose() } catch { }
                }
                $script:preloadWorkerHandles = $null
                try { $script:preloadPool.Close(); $script:preloadPool.Dispose() } catch { }
                $script:preloadPool = $null

                if ($isCanceled) {
                    $txtStatus.Text = "Canceled: $compFiles / $totFiles files ($doneSizeText) cached.$skipSuffix"
                } elseif ($failFiles -gt 0) {
                    $txtStatus.Text = "Completed with $failFiles error(s): $compFiles files ($doneSizeText) cached.$skipSuffix"
                } else {
                    $prgPreload.Value = 100
                    $txtStatus.Text = "Completed: $compFiles files ($doneSizeText) cached in $cDir.$skipSuffix"
                }
                $txtDetail.Text = "Avg speed: $speedMbps MB/s | Elapsed: $elapsedText"

                & $setPreloadControlsEnabled $true
                $btnClose.IsEnabled = $true
                $btnClose.Content = "Close"
            } else {
                $txtStatus.Text = "[3/3] Downloading $doneCount / $totFiles files ($pct%) — $doneSizeText / $totalSizeText ($speedMbps MB/s)"
                $txtDetail.Text = "Current: $currItem | Elapsed: $elapsedText"
            }
        })
        $script:preloadTimer.Start()
    })

    $pWin.ShowDialog() | Out-Null
}

$btnPreloadFolders.Add_Click({
    if ($lstMounts.SelectedItem) {
        $m = $global:appConfig.Mounts | Where-Object { $_.Id -eq $lstMounts.SelectedItem.Id }
        if ($m -and (Get-MountPID $m.DriveLetter)) {
            Show-PreloadFoldersDialog $m
        }
    }
})

function Show-UserGuideDialog {
    $portalUrl = "https://apps-st.fisheries.noaa.gov/jira/servicedesk/customer/portal/14/create/394"
    [xml]$guideXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="GCS Bucket Mounting Tool — Interactive User Guide"
        Width="740" Height="630" WindowStartupLocation="CenterOwner" ResizeMode="CanMinimize" Background="#F1F5F9" FontFamily="Segoe UI">
    <Window.Resources>
        <Style TargetType="Button">
            <Setter Property="Foreground" Value="White"/><Setter Property="BorderThickness" Value="0"/><Setter Property="FontSize" Value="12.5"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Opacity" Value="0.88"/></Trigger>
                            <Trigger Property="IsPressed" Value="True"><Setter TargetName="bd" Property="Opacity" Value="0.76"/></Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>
    <Grid Margin="14">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <Border Grid.Row="0" Background="#0F172A" CornerRadius="8" Padding="14,10" Margin="0,0,0,10">
            <StackPanel>
                <TextBlock Text="GCS Bucket Mounting Tool — Interactive User Guide" FontSize="16" FontWeight="Bold" Foreground="#F8FAFC"/>
                <TextBlock Text="Step-by-step tutorial, full feature overview, performance tuning presets, and NMFS OCIO Custom OAuth setup." FontSize="11.5" Foreground="#94A3B8" Margin="0,2,0,0"/>
            </StackPanel>
        </Border>

        <TabControl Name="tabUserGuide" Grid.Row="1" Background="#FFFFFF" BorderBrush="#CBD5E1" BorderThickness="1" Padding="4">
            <TabItem Header="1. Quick Start Tutorial" FontWeight="SemiBold">
                <ScrollViewer VerticalScrollBarVisibility="Auto" Padding="14">
                    <StackPanel>
                        <Border Background="#F8FAFC" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="6" Padding="12" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Step 1: Verify Settings &amp; Paths (First-Time Setup)" FontWeight="Bold" FontSize="13.5" Foreground="#0F172A"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#334155" Margin="0,4,0,0" Text="• Click Settings in the left sidebar.&#10;• (Recommended) Enter your NMFS Custom OAuth Client ID &amp; Secret at the top to avoid Rclone's shared Google sign-in rate limit (see Tab 4).&#10;• Confirm Rclone Folder Path and WinFSP Bin Path (optional if already in system PATH), and set Cache Directory on an SSD with plenty of free space (e.g., C:\RcloneCache)."/>
                            </StackPanel>
                        </Border>
                        <Border Background="#F8FAFC" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="6" Padding="12" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Step 2: Sign In to Google Cloud" FontWeight="Bold" FontSize="13.5" Foreground="#0F172A"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#334155" Margin="0,4,0,0" Text="• Click Sign In to Google Cloud on the main window.&#10;• Complete sign-in in your browser and grant permission. The status banner turns green ([OK] Authenticated Successfully) and unlocks the drive form."/>
                            </StackPanel>
                        </Border>
                        <Border Background="#F8FAFC" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="6" Padding="12" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Step 3: Add &amp; Mount a GCS Bucket" FontWeight="Bold" FontSize="13.5" Foreground="#0F172A"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#334155" Margin="0,4,0,0" Text="• (Optional) Enter your GCP Project ID and click Fetch Buckets to populate the dropdown, or type the exact Bucket Name directly.&#10;• Pick an available Drive Letter (e.g., X: or Z:), optionally check Auto-mount this drive at Windows login, and click Save and Mount.&#10;• The drive card in Configured Drives turns green (Mounted). Click Open Drive to browse it in Windows File Explorer."/>
                            </StackPanel>
                        </Border>
                        <Border Background="#F8FAFC" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="6" Padding="12" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Step 4: Preload &amp; Cache Folders for Faster Access" FontWeight="Bold" FontSize="13.5" Foreground="#0F172A"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#334155" Margin="0,4,0,0" Text="• Single-click a Mounted drive in Configured Drives and click Preload.&#10;• Click Add Folder... to queue one or more folders inside that drive (selections are saved per drive until removed).&#10;• Keep Max File Size (MB) at 10 + Preload MP4 headers checked to cache all CSV/JSON metadata and smart 64 KB MP4 headers without downloading full videos (set 0 for all files).&#10;• Optionally uncheck Include subfolders for root-only files, or click Add Exclude... to skip specific subfolders, then click Start Preload."/>
                            </StackPanel>
                        </Border>
                        <Border Background="#F8FAFC" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="6" Padding="12" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Step 5: Edit, Disconnect, or Reconnect a Drive" FontWeight="Bold" FontSize="13.5" Foreground="#0F172A"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#334155" Margin="0,4,0,0" Text="• Single-click any drive card to use Open Drive, Preload, Connect, or Disconnect.&#10;• Double-click a drive card to load its settings into the right panel, then click Update and Mount (or Delete to remove it)."/>
                            </StackPanel>
                        </Border>
                    </StackPanel>
                </ScrollViewer>
            </TabItem>

            <TabItem Header="2. Features &amp; Capabilities" FontWeight="SemiBold">
                <ScrollViewer VerticalScrollBarVisibility="Auto" Padding="14">
                    <StackPanel>
                        <Border Background="#F8FAFC" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="6" Padding="11" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Multi-Bucket Mounting &amp; Full VFS SSD Caching" FontWeight="Bold" FontSize="13" Foreground="#0F172A"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#334155" Margin="0,3,0,0" Text="Mounts multiple GCS buckets simultaneously via WinFsp and Rclone (--vfs-cache-mode full), storing recently read chunks and writes in your local Cache Directory with configurable Max Cache Storage Size (GB) and Cache TTL (Hours)."/>
                            </StackPanel>
                        </Border>
                        <Border Background="#F8FAFC" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="6" Padding="11" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Preload Folders (32-Thread Parallel Cache Warmer)" FontWeight="Bold" FontSize="13" Foreground="#0F172A"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#334155" Margin="0,3,0,0" Text="Warms directory listings (vfs/refresh) and downloads matching files in parallel across 32 threads with live scan/download progress, MB/s speed, Cancel support, persistent per-drive folder selections, Exclude Folders, Include Subfolders toggle, Max File Size filter, smart 64 KB MP4 header preloading, and automatic skipping of already-cached files."/>
                            </StackPanel>
                        </Border>
                        <Border Background="#F8FAFC" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="6" Padding="11" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Custom OAuth2 Client Support (DPAPI-Encrypted)" FontWeight="Bold" FontSize="13" Foreground="#0F172A"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#334155" Margin="0,3,0,0" Text="Lets you enter your own Google OAuth2 Client ID &amp; Secret in Global Settings to bypass Rclone's shared rate limits. Secrets are masked in the UI and encrypted at rest using Windows DPAPI."/>
                            </StackPanel>
                        </Border>
                        <Border Background="#F8FAFC" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="6" Padding="11" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Auto-Mount at Login, System Tray &amp; WinFsp Health Repair" FontWeight="Bold" FontSize="13" Foreground="#0F172A"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#334155" Margin="0,3,0,0" Text="• Auto-mounts flagged drives silently at Windows login (-AutoMount) and runs in the system tray.&#10;• Automatically detects corrupted Windows WinFsp.Np NetworkProvider registry entries (which cause 'Disconnected Network Drive' red X icons) and offers 1-click UAC repair.&#10;• Background GCS folder-delete reconciliation keeps empty folder records clean in Google Cloud Console."/>
                            </StackPanel>
                        </Border>
                    </StackPanel>
                </ScrollViewer>
            </TabItem>

            <TabItem Header="3. Performance Tuning" FontWeight="SemiBold">
                <ScrollViewer VerticalScrollBarVisibility="Auto" Padding="14">
                    <StackPanel>
                        <Border Background="#ECFDF5" BorderBrush="#A7F3D0" BorderThickness="1" CornerRadius="6" Padding="11" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Preset A: Many Small Files + Video Review (e.g., FishVue Interpret)" FontWeight="Bold" FontSize="13" Foreground="#065F46"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#064E3B" Margin="0,4,0,0" Text="• Read Chunk Size: 1–4 MB  |  Read Ahead: 0–16 MB  |  Buffer: 16 MB  |  Streams: 4&#10;• Directory Cache Time: 60 min  |  Attribute Timeout: 3600 sec&#10;• Check: Fast Fingerprint, Skip Checksum, Skip Modification Times&#10;• Uncheck: Force HTTP/1.1 (keep HTTP/2 enabled for multiplexing)&#10;• Tip: Run Preload Folders (Max File Size = 10 MB + Preload MP4 headers) before opening datasets."/>
                            </StackPanel>
                        </Border>
                        <Border Background="#EFF6FF" BorderBrush="#BFDBFE" BorderThickness="1" CornerRadius="6" Padding="11" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Preset B: Large Sequential File Transfers / Full Video Streaming" FontWeight="Bold" FontSize="13" Foreground="#1E40AF"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#1E3A8A" Margin="0,4,0,0" Text="• Read Chunk Size: 32–64 MB  |  Read Ahead: 128–256 MB  |  Buffer: 64 MB  |  Streams: 8–12&#10;• Parallel Files (--transfers): 8–16  |  Metadata Checkers: 16&#10;• Uncheck: Force HTTP/1.1 (HTTP/2 maximizes throughput on fast links)."/>
                            </StackPanel>
                        </Border>
                        <Border Background="#FFFBEB" BorderBrush="#FDE68A" BorderThickness="1" CornerRadius="6" Padding="11" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Preset C: Shared Team Folders (Frequent External Uploads)" FontWeight="Bold" FontSize="13" Foreground="#92400E"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#78350F" Margin="0,4,0,0" Text="• Directory Cache Time: 0–1 min (0 = 15s refresh)  |  Attribute Timeout: 5–10 sec&#10;• Uncheck: Skip Checksum &amp; Skip Modification Times if strict integrity or original timestamps are required."/>
                            </StackPanel>
                        </Border>
                        <Border Background="#F8FAFC" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="6" Padding="11">
                            <StackPanel>
                                <TextBlock Text="When to Use Special Network &amp; Mount Flags" FontWeight="Bold" FontSize="13" Foreground="#0F172A"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#334155" Margin="0,4,0,0" Text="• Mount as Network Drive (--network-mode): ENABLE for daily Explorer browsing to stop Windows Search indexing delays. DISABLE if legacy software requires a local fixed disk.&#10;• Force HTTP/1.1 (Disable HTTP/2): Leave UNCHECKED on normal networks. Enable ONLY if a corporate proxy/VPN drops or stalls HTTP/2 connections.&#10;• Bulk Small-File Copies: Prefer Preload Folders or 'rclone copy --transfers 32' over Windows Explorer drag-and-drop (Explorer copies 1 file at a time)."/>
                            </StackPanel>
                        </Border>
                    </StackPanel>
                </ScrollViewer>
            </TabItem>

            <TabItem Header="4. Custom OAuth (NMFS Portal)" FontWeight="SemiBold">
                <ScrollViewer VerticalScrollBarVisibility="Auto" Padding="14">
                    <StackPanel>
                        <Border Background="#FEF2F2" BorderBrush="#FECACA" BorderThickness="1" CornerRadius="6" Padding="11" Margin="0,0,0,10">
                            <StackPanel>
                                <TextBlock Text="Why Request a Custom OAuth Client ID &amp; Secret?" FontWeight="Bold" FontSize="13" Foreground="#991B1B"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#7F1D1D" Margin="0,4,0,0" Text="By default, Rclone uses a single shared built-in Google OAuth client across all users worldwide. During busy periods, Google enforces sign-in and API rate limits (403 rate_limit_exceeded / quota errors). Using your own NOAA/NMFS Google OAuth Client ID &amp; Secret gives you dedicated quota and reliable sign-in."/>
                            </StackPanel>
                        </Border>

                        <Border Background="#F8FAFC" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="6" Padding="12" Margin="0,0,0,10">
                            <StackPanel>
                                <TextBlock Text="How to Request Credentials from NMFS OCIO Fisheries Digital Service Portal" FontWeight="Bold" FontSize="13" Foreground="#0F172A"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#334155" Margin="0,5,0,0" Text="1. Open the NMFS OCIO Fisheries Digital Service Portal request form using the button below:&#10;   https://apps-st.fisheries.noaa.gov/jira/servicedesk/customer/portal/14/create/394&#10;&#10;2. Sign in with your NOAA credentials if prompted and submit a ticket requesting a Google Drive / Cloud API Desktop OAuth2 Client ID &amp; Client Secret:&#10;   • Summary: Request Google API OAuth2 Client ID &amp; Secret for Rclone GCS Mounting Tool&#10;   • Application Type: Desktop / Native App (Installed Application, localhost redirect)&#10;   • Justification: Dedicated OAuth2 credentials to overcome Rclone's shared Google sign-in rate limit when mounting NOAA GCS buckets.&#10;&#10;3. Once OCIO provides your Client ID and Client Secret:&#10;   • Open Global Settings in this app (first card at the top: Google Drive API - Custom OAuth Client).&#10;   • Paste your Client ID and Client Secret, then click Save Settings.&#10;   • Click Sign In / Re-Authenticate on the main window to activate your custom credentials."/>
                                <StackPanel Orientation="Horizontal" Margin="0,12,0,0">
                                    <Button Name="btnOpenNmfsPortal" Content="Open NMFS OCIO Service Portal" Width="220" Height="32" Background="#2563EB" Margin="0,0,8,0"/>
                                    <Button Name="btnCopyNmfsUrl" Content="Copy Portal URL" Width="130" Height="32" Background="#475569"/>
                                </StackPanel>
                            </StackPanel>
                        </Border>
                    </StackPanel>
                </ScrollViewer>
            </TabItem>

            <TabItem Header="5. Troubleshooting &amp; Verify Cache" FontWeight="SemiBold">
                <ScrollViewer VerticalScrollBarVisibility="Auto" Padding="14">
                    <StackPanel>
                        <Border Background="#F8FAFC" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="6" Padding="11" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Verify Cache vs. Network Reads (PowerShell / Logs)" FontWeight="Bold" FontSize="13" Foreground="#0F172A"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#334155" Margin="0,4,0,0" Text="• Check %APPDATA%\GCSMountApp\rclone_&lt;drive&gt;.log: every 60s it logs 'objects N ... total size X GiB'. If size stays flat while your app opens files, reads are hitting local SSD cache.&#10;• Or run in PowerShell (replace 5595 with your drive's RC port) before and after loading:&#10;  (Invoke-RestMethod http://127.0.0.1:5595/core/stats -Method Post).bytes&#10;• Or check Windows Resource Monitor (resmon.exe) → Network vs. Disk activity on rclone.exe."/>
                            </StackPanel>
                        </Border>
                        <Border Background="#F8FAFC" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="6" Padding="11">
                            <StackPanel>
                                <TextBlock Text="Common Fixes" FontWeight="Bold" FontSize="13" Foreground="#0F172A"/>
                                <TextBlock TextWrapping="Wrap" FontSize="12" Foreground="#334155" Margin="0,4,0,0" Text="• 'Disconnected Network Drive' (red X) in Explorer: Open Settings and click Save Settings (accept UAC prompt to repair WinFsp.Np), then restart Explorer.&#10;• Slow small-file copying in Explorer: Explorer copies 1 file at a time; use Preload Folders or 'rclone copy --transfers 32' / 'robocopy /MT:16'.&#10;• Google sign-in rate limit: Request a dedicated Client ID &amp; Secret via Tab 4 and enter them at the top of Settings.&#10;• Logs &amp; config folder: %APPDATA%\GCSMountApp (settings_multi.json, rclone.log, rclone_&lt;drive&gt;.log)."/>
                            </StackPanel>
                        </Border>
                    </StackPanel>
                </ScrollViewer>
            </TabItem>
        </TabControl>

        <StackPanel Grid.Row="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,10,0,0">
            <Button Name="btnGuideOpenSettings" Content="Open Global Settings" Width="155" Height="32" Background="#0EA5E9" Margin="0,0,8,0"/>
            <Button Name="btnCloseGuide" Content="Close" Width="90" Height="32" Background="#475569"/>
        </StackPanel>
    </Grid>
</Window>
"@

    $gReader = New-Object System.Xml.XmlNodeReader $guideXaml
    $gWin = [Windows.Markup.XamlReader]::Load($gReader)
    $gWin.Owner = $window

    $btnOpenPortal = $gWin.FindName("btnOpenNmfsPortal")
    $btnCopyUrl = $gWin.FindName("btnCopyNmfsUrl")
    $btnGuideOpenSettings = $gWin.FindName("btnGuideOpenSettings")
    $btnCloseGuide = $gWin.FindName("btnCloseGuide")

    $btnOpenPortal.Add_Click({
        try { Start-Process $portalUrl } catch {
            [System.Windows.MessageBox]::Show("Could not open browser. URL:`n$portalUrl", "Open Portal", 0, 48) | Out-Null
        }
    })
    $btnCopyUrl.Add_Click({
        try {
            [System.Windows.Clipboard]::SetText($portalUrl)
            $btnCopyUrl.Content = "Copied!"
        } catch { }
    })
    $btnGuideOpenSettings.Add_Click({
        $gWin.Close()
        $btnGlobalSet.RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Button]::ClickEvent)))
    })
    $btnCloseGuide.Add_Click({ $gWin.Close() })

    $gWin.ShowDialog() | Out-Null
}

$btnUserGuide.Add_Click({ Show-UserGuideDialog })
$btnQuickGuide.Add_Click({ Show-UserGuideDialog })

$lstMounts.Add_MouseDoubleClick({
    if ($lstMounts.SelectedItem) { Import-IntoEditor $lstMounts.SelectedItem.Id }
})

$btnResetForm.Add_Click({ Reset-Editor })

$btnFetchBuckets.Add_Click({
    $projId = $txtProject.Text.Trim()
    
    # SMART INTERCEPTOR: Prevent Google Cloud API rejection for missing Project ID
    if ([string]::IsNullOrWhiteSpace($projId)) {
        [System.Windows.MessageBox]::Show("A Project ID is required to fetch a list of buckets from Google Cloud.`n`nPlease enter your Project ID above, or manually type your exact Bucket Name below to skip fetching.", "Project ID Required", 0, 48)
        return
    }

    $btnFetchBuckets.IsEnabled = $false
    $btnFetchBuckets.Content = "Fetching..."
    [System.Windows.Forms.Application]::DoEvents()

    $rCmd = Get-RcloneExe
    if (-not $rCmd) {
        [System.Windows.MessageBox]::Show("Rclone not found. Please set the path in Settings.", "Error", 0, 16)
        $btnFetchBuckets.IsEnabled = $true
        $btnFetchBuckets.Content = "Fetch Buckets"
        return
    }

    $projFlag = "--gcs-project-number `"$projId`""

    $fetchRes = Invoke-SilentProcess $rCmd "lsf gcs_base: --dirs-only $projFlag"
    
    if ($fetchRes.ExitCode -eq 0) {
        $buckets = $fetchRes.Output -split "\r?\n" | ForEach-Object { $_.Trim() -replace '/$', '' } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        if ($buckets) {
            $cmbBucket.ItemsSource = @($buckets)
            $cmbBucket.IsDropDownOpen = $true
        } else {
            [System.Windows.MessageBox]::Show("No buckets found or accessible using these credentials.", "Info", 0, 64)
        }
    } else {
        [System.Windows.MessageBox]::Show("Failed to fetch buckets. Check permissions.`n`nError details:`n$($fetchRes.Error)", "Fetch Error", 0, 16)
    }

    $btnFetchBuckets.IsEnabled = $true
    $btnFetchBuckets.Content = "Fetch Buckets"
})

$btnGlobalSet.Add_Click({
    [xml]$setXamlXml = $globalSetXamlString
    $setReader = (New-Object System.Xml.XmlNodeReader $setXamlXml)
    $setWindow = [Windows.Markup.XamlReader]::Load($setReader)
    $setWindow.Owner = $window

    $txtRc = $setWindow.FindName("txtRc"); $txtWf = $setWindow.FindName("txtWf")
    $txtCacheDir = $setWindow.FindName("txtCacheDir"); $txtCacheSize = $setWindow.FindName("txtCacheSize"); $txtCacheAge = $setWindow.FindName("txtCacheAge")
    $txtTransfers = $setWindow.FindName("txtTransfers"); $txtCheckers = $setWindow.FindName("txtCheckers")
    $txtBufferMb = $setWindow.FindName("txtBufferMb"); $txtReadAheadMb = $setWindow.FindName("txtReadAheadMb")
    $sldMtStreams = $setWindow.FindName("sldMtStreams"); $txtMtStreamsVal = $setWindow.FindName("txtMtStreamsVal"); $txtChunkMb = $setWindow.FindName("txtChunkMb")
    $chkDefaultHttp11 = $setWindow.FindName("chkDefaultHttp11"); $chkNetworkMode = $setWindow.FindName("chkNetworkMode")
    $txtDirCacheMin = $setWindow.FindName("txtDirCacheMin"); $txtAttrTimeoutSec = $setWindow.FindName("txtAttrTimeoutSec")
    $chkFastFingerprint = $setWindow.FindName("chkFastFingerprint"); $chkNoChecksum = $setWindow.FindName("chkNoChecksum"); $chkNoModtime = $setWindow.FindName("chkNoModtime")
    $txtOAuthClientId = $setWindow.FindName("txtOAuthClientId"); $pwdOAuthClientSecret = $setWindow.FindName("pwdOAuthClientSecret"); $txtOAuthClientSecret = $setWindow.FindName("txtOAuthClientSecret"); $chkShowOAuthSecret = $setWindow.FindName("chkShowOAuthSecret")
    $btnBrowseRc = $setWindow.FindName("btnBrowseRc"); $btnBrowseWf = $setWindow.FindName("btnBrowseWf"); $btnBrowseCache = $setWindow.FindName("btnBrowseCache")
    $btnSaveGlobal = $setWindow.FindName("btnSaveGlobal")

    Set-ConfigDefaults $global:appConfig | Out-Null
    $txtRc.Text = $global:appConfig.Global.RclonePath
    $txtWf.Text = $global:appConfig.Global.WinFspPath
    $txtCacheDir.Text = Get-GlobalConfigValue "CacheDir"
    $txtCacheSize.Text = Get-GlobalConfigValue "CacheMaxSize"
    $txtCacheAge.Text = Get-GlobalConfigValue "CacheMaxAge"
    $txtTransfers.Text = Get-GlobalConfigValue "TransferCount"
    $txtCheckers.Text = Get-GlobalConfigValue "CheckerCount"
    $txtBufferMb.Text = Get-GlobalConfigValue "BufferSizeMb"
    $txtReadAheadMb.Text = Get-GlobalConfigValue "ReadAheadMb"
    $mtVal = [int](Convert-ToPositiveIntegerText (Get-GlobalConfigValue "MultiThreadStreams") "8" 1 12)
    $sldMtStreams.Value = $mtVal
    $txtMtStreamsVal.Text = "$mtVal"
    $sldMtStreams.Add_ValueChanged({ $txtMtStreamsVal.Text = "$([int]$sldMtStreams.Value)" })
    $txtChunkMb.Text = Get-GlobalConfigValue "ChunkSizeMb"
    $chkDefaultHttp11.IsChecked = ((Convert-ToBoolText (Get-GlobalConfigValue "DisableHttp2") "False") -eq "True")
    $chkNetworkMode.IsChecked = ((Convert-ToBoolText (Get-GlobalConfigValue "NetworkMode") "False") -eq "True")
    $txtDirCacheMin.Text = Get-GlobalConfigValue "DirCacheTimeMin"
    $txtAttrTimeoutSec.Text = Get-GlobalConfigValue "AttrTimeoutSec"
    $chkFastFingerprint.IsChecked = ((Convert-ToBoolText (Get-GlobalConfigValue "FastFingerprint") "True") -eq "True")
    $chkNoChecksum.IsChecked = ((Convert-ToBoolText (Get-GlobalConfigValue "NoChecksum") "False") -eq "True")
    $chkNoModtime.IsChecked = ((Convert-ToBoolText (Get-GlobalConfigValue "NoModtime") "False") -eq "True")
    $origOAuthClientId = (Get-GlobalConfigValue "OAuthClientId").Trim()
    $origOAuthClientSecret = (Unprotect-OAuthSecret (Get-GlobalConfigValue "OAuthClientSecret")).Trim()
    $txtOAuthClientId.Text = $origOAuthClientId
    $pwdOAuthClientSecret.Password = $origOAuthClientSecret
    $txtOAuthClientSecret.Text = $origOAuthClientSecret

    $chkShowOAuthSecret.Add_Checked({
        $txtOAuthClientSecret.Text = $pwdOAuthClientSecret.Password
        $pwdOAuthClientSecret.Visibility = [System.Windows.Visibility]::Collapsed
        $txtOAuthClientSecret.Visibility = [System.Windows.Visibility]::Visible
    })
    $chkShowOAuthSecret.Add_Unchecked({
        $pwdOAuthClientSecret.Password = $txtOAuthClientSecret.Text
        $txtOAuthClientSecret.Visibility = [System.Windows.Visibility]::Collapsed
        $pwdOAuthClientSecret.Visibility = [System.Windows.Visibility]::Visible
    })

    $btnBrowseRc.Add_Click({ $d = New-Object System.Windows.Forms.FolderBrowserDialog; if ($d.ShowDialog() -eq 'OK') { $txtRc.Text = $d.SelectedPath } })
    $btnBrowseWf.Add_Click({ $d = New-Object System.Windows.Forms.FolderBrowserDialog; if ($d.ShowDialog() -eq 'OK') { $txtWf.Text = $d.SelectedPath } })
    $btnBrowseCache.Add_Click({ $d = New-Object System.Windows.Forms.FolderBrowserDialog; if ($d.ShowDialog() -eq 'OK') { $txtCacheDir.Text = $d.SelectedPath } })

    $btnSaveGlobal.Add_Click({
        $global:appConfig.Global.RclonePath = $txtRc.Text.Trim()
        $global:appConfig.Global.WinFspPath = $txtWf.Text.Trim()
        Reset-CachedExePaths
        $cacheDir = if ($txtCacheDir.Text) { $txtCacheDir.Text.Trim() } else { "C:\RcloneCache" }
        Set-GlobalConfigValue "CacheDir" $cacheDir
        Set-GlobalConfigValue "CacheMaxSize" (Convert-ToPositiveIntegerText $txtCacheSize.Text "20" 1 1048576)
        Set-GlobalConfigValue "CacheMaxAge" (Convert-ToPositiveIntegerText $txtCacheAge.Text "1" 1 8760)
        Set-GlobalConfigValue "TransferCount" (Convert-ToPositiveIntegerText $txtTransfers.Text "8" 1 128)
        Set-GlobalConfigValue "CheckerCount" (Convert-ToPositiveIntegerText $txtCheckers.Text "16" 1 256)
        Set-GlobalConfigValue "BufferSizeMb" (Convert-ToPositiveIntegerText $txtBufferMb.Text "64" 1 4096)
        Set-GlobalConfigValue "ReadAheadMb" (Convert-ToPositiveIntegerText $txtReadAheadMb.Text "256" 0 65536)
        Set-GlobalConfigValue "MultiThreadStreams" (Convert-ToPositiveIntegerText "$([int]$sldMtStreams.Value)" "8" 1 12)
        Set-GlobalConfigValue "ChunkSizeMb" (Convert-ToPositiveIntegerText $txtChunkMb.Text "64" 1 4096)
        Set-GlobalConfigValue "DisableHttp2" $(if ($chkDefaultHttp11.IsChecked) { "True" } else { "False" })
        $wantNetworkMode = [bool]$chkNetworkMode.IsChecked
        if ($wantNetworkMode) {
            $npStatus = Get-WinFspNetworkProviderStatus
            if (-not $npStatus.IsHealthy) {
                $repairChoice = [System.Windows.MessageBox]::Show(
                    "Windows WinFsp Network Provider is not properly registered:`n$($npStatus.Reason)`n`nWithout this fix, drives mounted with --network-mode will appear as 'Disconnected Network Drive' (red X) in File Explorer.`n`nClick YES to repair the Windows registry entry now (requires Administrator approval), or NO to fall back to standard drive mode.",
                    "WinFsp Network Provider Issue Detected",
                    [System.Windows.MessageBoxButton]::YesNo,
                    [System.Windows.MessageBoxImage]::Warning
                )
                if ($repairChoice -eq [System.Windows.MessageBoxResult]::Yes) {
                    if (Repair-WinFspNetworkProviderOrder) {
                        [System.Windows.MessageBox]::Show(
                            "WinFsp.Np Network Provider order has been repaired.`n`nNote: Restart Windows File Explorer (or sign out and back in) so Explorer refreshes its network provider list.",
                            "Repair Successful",
                            [System.Windows.MessageBoxButton]::OK,
                            [System.Windows.MessageBoxImage]::Information
                        ) | Out-Null
                    } else {
                        [System.Windows.MessageBox]::Show(
                            "Could not repair the WinFsp.Np registry entry (UAC canceled or insufficient permissions). Falling back to standard drive mode so drives display properly.",
                            "Repair Not Completed",
                            [System.Windows.MessageBoxButton]::OK,
                            [System.Windows.MessageBoxImage]::Warning
                        ) | Out-Null
                        $wantNetworkMode = $false
                    }
                } else {
                    $wantNetworkMode = $false
                }
            }
        }
        Set-GlobalConfigValue "NetworkMode" $(if ($wantNetworkMode) { "True" } else { "False" })
        Set-GlobalConfigValue "DirCacheTimeMin" (Convert-ToPositiveIntegerText $txtDirCacheMin.Text "5" 0 10080)
        Set-GlobalConfigValue "AttrTimeoutSec" (Convert-ToPositiveIntegerText $txtAttrTimeoutSec.Text "10" 0 3600)
        $fastFingerprintText = if ($chkFastFingerprint.IsChecked) { "True" } else { "False" }
        $noChecksumText = if ($chkNoChecksum.IsChecked) { "True" } else { "False" }
        $noModtimeText = if ($chkNoModtime.IsChecked) { "True" } else { "False" }
        Set-GlobalConfigValue "FastFingerprint" $fastFingerprintText
        Set-GlobalConfigValue "NoChecksum" $noChecksumText
        Set-GlobalConfigValue "NoModtime" $noModtimeText

        $newOAuthClientId = if ($txtOAuthClientId.Text) { $txtOAuthClientId.Text.Trim() } else { "" }
        $newOAuthClientSecret = if ($chkShowOAuthSecret.IsChecked) {
            if ($txtOAuthClientSecret.Text) { $txtOAuthClientSecret.Text.Trim() } else { "" }
        } else {
            if ($pwdOAuthClientSecret.Password) { $pwdOAuthClientSecret.Password.Trim() } else { "" }
        }
        $oauthChanged = ($newOAuthClientId -ne $origOAuthClientId) -or ($newOAuthClientSecret -ne $origOAuthClientSecret)
        Set-GlobalConfigValue "OAuthClientId" $newOAuthClientId
        Set-GlobalConfigValue "OAuthClientSecret" (Protect-OAuthSecret $newOAuthClientSecret)
        
        Save-Config; $setWindow.Close()

        if ($oauthChanged) {
            [System.Windows.MessageBox]::Show(
                "Custom OAuth Client settings saved.`n`nClick 'Sign In to Google Cloud' (or 'Re-Authenticate') on the main window to authenticate using your updated OAuth credentials.",
                "Re-Authentication Required",
                [System.Windows.MessageBoxButton]::OK,
                [System.Windows.MessageBoxImage]::Information
            ) | Out-Null
        }

        $pidMap = Get-ActiveMountPidMap
        $activeMounts = @($global:appConfig.Mounts | Where-Object { $null -ne (Get-MountPID $_.DriveLetter $pidMap) })
        if ($activeMounts.Count -gt 0) {
            $remountChoice = [System.Windows.MessageBox]::Show(
                "Global settings saved.`n`n$($activeMounts.Count) drive(s) are currently mounted. Remount them now so the new settings take effect?",
                "Remount Active Drives?",
                [System.Windows.MessageBoxButton]::YesNo,
                [System.Windows.MessageBoxImage]::Question
            )
            if ($remountChoice -eq [System.Windows.MessageBoxResult]::Yes) {
                foreach ($am in $activeMounts) { Start-MountJob $am | Out-Null }
                Update-Sidebar
            }
        }
    })
    $setWindow.ShowDialog() | Out-Null
})

$btnDelete.Add_Click({
    if ($global:CurrentEditId -and $global:CurrentEditId -ne "NEW") {
        $m = $global:appConfig.Mounts | Where-Object { $_.Id -eq $global:CurrentEditId }
        Stop-MountJob $m.DriveLetter
        $global:appConfig.Mounts = @($global:appConfig.Mounts | Where-Object { $_.Id -ne $global:CurrentEditId })
        Save-Config; Update-StartupShortcut; Update-Sidebar
        Reset-Editor
    }
})

$btnConnect.Add_Click({
    if ($lstMounts.SelectedItem) {
        $btnConnect.IsEnabled = $false
        $btnConnect.Content = "Validating..."
        [System.Windows.Forms.Application]::DoEvents()
        
        $m = $global:appConfig.Mounts | Where-Object { $_.Id -eq $lstMounts.SelectedItem.Id }
        $success = Start-MountJob $m
        
        Update-Sidebar
        $btnConnect.Content = "Connect"
        
        if ($success) {
            $btnOpenDrive.IsEnabled = $true
            $btnPreloadFolders.IsEnabled = $true
            $btnDisconnect.IsEnabled = $true
        } else {
            $btnOpenDrive.IsEnabled = $false
            $btnPreloadFolders.IsEnabled = $false
            $btnConnect.IsEnabled = $true
        }
        
        if ($global:CurrentEditId -eq $m.Id) { Import-IntoEditor $m.Id }
        foreach ($item in $lstMounts.Items) { if ($item.Id -eq $m.Id) { $lstMounts.SelectedItem = $item; break } }
    }
})

$btnDisconnect.Add_Click({
    if ($lstMounts.SelectedItem) {
        $m = $global:appConfig.Mounts | Where-Object { $_.Id -eq $lstMounts.SelectedItem.Id }
        Stop-MountJob $m.DriveLetter
        Update-Sidebar
        $btnOpenDrive.IsEnabled = $false; $btnPreloadFolders.IsEnabled = $false; $btnConnect.IsEnabled = $true; $btnDisconnect.IsEnabled = $false
        if ($global:CurrentEditId -eq $m.Id) { Import-IntoEditor $m.Id }
        foreach ($item in $lstMounts.Items) { if ($item.Id -eq $m.Id) { $lstMounts.SelectedItem = $item; break } }
    }
})

$btnSaveMount.Add_Click({
    if ([string]::IsNullOrWhiteSpace($cmbBucket.Text) -or $null -eq $cmbDrive.SelectedItem) {
        [System.Windows.MessageBox]::Show("Bucket name and Drive Letter are required.", "Input Error", 0, 48); return
    }

    $btnSaveMount.IsEnabled = $false
    $btnSaveMount.Content = "Validating..."
    [System.Windows.Forms.Application]::DoEvents()

    $targetId = $global:CurrentEditId
    if ($targetId -eq "NEW") {
        $targetId = [guid]::NewGuid().ToString()
        $newMount = [PSCustomObject]@{ Id = $targetId; BucketName = ""; ProjectId = ""; DriveLetter = ""; AutoMount = $false }
        $global:appConfig.Mounts += $newMount
    }

    for ($i=0; $i -lt $global:appConfig.Mounts.Count; $i++) {
        if ($global:appConfig.Mounts[$i].Id -eq $targetId) {
            $global:appConfig.Mounts[$i].BucketName = $cmbBucket.Text.Trim()
            $global:appConfig.Mounts[$i].ProjectId = $txtProject.Text.Trim()
            $global:appConfig.Mounts[$i].DriveLetter = $cmbDrive.SelectedItem
            $global:appConfig.Mounts[$i].AutoMount = [bool]$chkAutoMount.IsChecked
            
            Save-Config; Update-StartupShortcut
            $success = Start-MountJob $global:appConfig.Mounts[$i]
            
            if (-not $success) {
                if ($global:CurrentEditId -eq "NEW") {
                    $global:appConfig.Mounts = @($global:appConfig.Mounts | Where-Object { $_.Id -ne $targetId })
                    $btnSaveMount.Content = "Save and Mount"
                } else {
                    $btnSaveMount.Content = "Update and Mount"
                }
                $btnSaveMount.IsEnabled = $true
                return
            }
            break
        }
    }
    
    Update-Sidebar
    Reset-Editor 
    $btnSaveMount.IsEnabled = $true
})

# --- 11. AutoMount Execution Branch ---
$startHidden = $false
if ($AutoMount) {
    $startHidden = $true
    # Smart network-ready wait (mounts immediately once GCS DNS resolves, up to 20s max)
    for ($waitSec = 0; $waitSec -lt 20; $waitSec++) {
        try {
            $addrs = [System.Net.Dns]::GetHostAddresses("storage.googleapis.com")
            if ($addrs -and $addrs.Count -gt 0) { break }
        } catch { }
        Start-Sleep -Seconds 1
    }
    foreach ($m in $global:appConfig.Mounts) { if ($m.AutoMount -eq $true) { Start-MountJob $m | Out-Null } }
}

# --- 12. Launch & Init ---
$initPidMap = Get-ActiveMountPidMap
Update-Sidebar $initPidMap
Reset-Editor
foreach ($m in $global:appConfig.Mounts) {
    if (Get-MountPID $m.DriveLetter $initPidMap) {
        Start-ConsoleFolderDeleteWatcher $m
    }
}

$global:LastMountStateSig = ""
$global:HealthTimer = New-Object System.Windows.Threading.DispatcherTimer
$global:HealthTimer.Interval = [TimeSpan]::FromSeconds(5)
$global:HealthTimer.Add_Tick({
    if ($global:WindowClosed -or $window.WindowState -eq [System.Windows.WindowState]::Minimized) { return }
    $pidMap = Get-ActiveMountPidMap
    $sigParts = @()
    foreach ($m in $global:appConfig.Mounts) {
        $running = ($null -ne (Get-MountPID $m.DriveLetter $pidMap)) -and (Test-Path "$($m.DriveLetter.TrimEnd(':')):\")
        $sigParts += "$($m.Id):$running"
    }
    $sig = $sigParts -join "|"
    if ($sig -ne $global:LastMountStateSig) {
        $global:LastMountStateSig = $sig
        $selId = if ($lstMounts.SelectedItem) { $lstMounts.SelectedItem.Id } else { $null }
        Update-Sidebar $pidMap
        if ($selId) {
            foreach ($item in $lstMounts.Items) {
                if ($item.Id -eq $selId) { $lstMounts.SelectedItem = $item; break }
            }
        }
    }
})

$window.Add_ContentRendered({
    Start-AsyncAuthCheck
    $global:HealthTimer.Start()
})

if ($startHidden) {
    $window.WindowState = [System.Windows.WindowState]::Minimized
    $window.ShowInTaskbar = $false
    $notifyIcon.Visible = $true
}

if (-not $global:WindowClosed) {
    try {
        $window.ShowDialog() | Out-Null
    } catch [System.InvalidOperationException] {
        Add-Content -Path $global:logPath -Value "$(Get-Date -Format 'yyyy/MM/dd HH:mm:ss') WARN  : Main window was already closed before ShowDialog could start: $($_.Exception.Message)" -ErrorAction SilentlyContinue
    }
}
