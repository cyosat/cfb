#requires -Version 5.1
$ErrorActionPreference = "Stop"

# --- CONFIGURATION ---
$ConcurrentConnections = 8    # Threads per file (Increase if you have 1Gbps+ internet)
$ChunkSizeMB           = 50   # Size of each part (50MB is efficient for large files)
# ---------------------

function Get-PlainText {
    param([Security.SecureString]$Secure)
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
    }
}

function Trim-PathSlashes {
    param([string]$Path)
    if ($null -eq $Path) { return "" }
    return $Path.Trim().Trim("/")
}

function Join-RemotePath {
    param([string]$Left, [string]$Right)
    if ([string]::IsNullOrWhiteSpace($Left)) { return $Right }
    if ([string]::IsNullOrWhiteSpace($Right)) { return $Left }
    return "$Left/$Right"
}

function Invoke-ApiJson {
    param(
        [string]$Method,
        [string]$Path,
        [object]$Body = $null
    )
    $uri = "$script:BaseUrl$Path"
    $headers = @{}
    if ($script:Token) {
        $headers["Authorization"] = "Bearer $script:Token"
    }
    $params = @{
        Method      = $Method
        Uri         = $uri
        Headers     = $headers
        ErrorAction = "Stop"
    }
    if ($null -ne $Body) {
        $json = $Body | ConvertTo-Json -Depth 8
        $params["ContentType"] = "application/json; charset=utf-8"
        $params["Body"] = [System.Text.Encoding]::UTF8.GetBytes($json)
    }
    return Invoke-RestMethod @params
}

function Get-Directory {
    param([string]$Id)
    if ([string]::IsNullOrWhiteSpace($Id)) {
        return (Invoke-ApiJson -Method "GET" -Path "/api/directories").data
    }
    $idEnc = [System.Uri]::EscapeDataString($Id)
    return (Invoke-ApiJson -Method "GET" -Path "/api/directories/$idEnc").data
}

function Ensure-RemoteDir {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $script:RootId
    }
    if ($script:DirCache.ContainsKey($Path)) {
        return $script:DirCache[$Path]
    }
    $currentId = $script:RootId
    $currentPath = ""
    $segments = $Path -split "/"
    foreach ($seg in $segments) {
        if ([string]::IsNullOrWhiteSpace($seg)) { continue }
        $currentPath = if ($currentPath) { "$currentPath/$seg" } else { $seg }
        if ($script:DirCache.ContainsKey($currentPath)) {
            $currentId = $script:DirCache[$currentPath]
            continue
        }
        $dir = Get-Directory -Id $currentId
        $files = @()
        if ($dir -and $dir.files) { $files = $dir.files }
        $child = $files | Where-Object { $_.dir -eq $true -and $_.name -eq $seg } | Select-Object -First 1
        if ($null -eq $child) {
            $resp = Invoke-ApiJson -Method "POST" -Path "/api/directories/" -Body @{ name = $seg; parent = $currentId }
            $childId = $resp.data.id
            if (-not $childId) { throw "Failed to create directory: $currentPath" }
        } else {
            $childId = $child.id
        }
        $script:DirCache[$currentPath] = $childId
        $currentId = $childId
    }
    return $currentId
}

function Upload-File {
    param(
        [string]$FilePath,
        [string]$DirId
    )
    
    $fileName = [System.IO.Path]::GetFileName($FilePath)
    $fileInfo = Get-Item -LiteralPath $FilePath
    $totalSize = $fileInfo.Length
    
    # 1. Initialize Upload
    $initResp = Invoke-ApiJson -Method "POST" -Path "/api/upload/init" -Body @{
        target_dir_id = $DirId
        name          = $fileName
    }
    
    $sessionId = if ($initResp.session_id) { $initResp.session_id } elseif ($initResp.data) { $initResp.data.session_id }
    if (-not $sessionId) { throw "Failed to init upload for $fileName" }
    $sessionIdEnc = [System.Uri]::EscapeDataString($sessionId)

    Write-Host "Uploading: $fileName ($([math]::Round($totalSize / 1MB, 2)) MB) with $script:GlobalConcurrency threads..." -ForegroundColor Cyan

    # 2. Prepare Chunk Queue
    $queue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
    $chunkSizeBytes = $script:GlobalChunkSizeMB * 1MB
    
    $offset = 0
    $partCount = 0
    while ($offset -lt $totalSize) {
        $length = [Math]::Min($chunkSizeBytes, $totalSize - $offset)
        $task = [PSCustomObject]@{
            Offset = $offset
            Length = $length
            End    = $offset + $length - 1
            Index  = $partCount
        }
        $queue.Enqueue($task)
        $offset += $length
        $partCount++
    }

    # 3. Define Worker ScriptBlock
    $workerScript = {
        param($Queue, $FilePath, $BaseUrl, $Token, $SessionIdEnc, $TotalSize)
        $ErrorActionPreference = "Stop"
        
        # Open File Shared Read
        $fs = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        
        try {
            $task = $null
            while ($Queue.TryDequeue([ref]$task)) {
                $attempt = 1
                $success = $false
                
                # Read Buffer
                $buffer = New-Object byte[] $task.Length
                $fs.Seek($task.Offset, [System.IO.SeekOrigin]::Begin) | Out-Null
                $fs.Read($buffer, 0, $task.Length) | Out-Null
                
                # Upload with Retries
                while ($attempt -le 3 -and -not $success) {
                    try {
                        $headers = @{
                            "Content-Range" = "bytes $($task.Offset)-$($task.End)/$TotalSize"
                        }
                        if ($Token) { $headers["Authorization"] = "Bearer $Token" }
                        
                        $uri = "$BaseUrl/api/upload/$SessionIdEnc"
                        Invoke-RestMethod -Method POST -Uri $uri -Headers $headers -Body $buffer -ContentType "application/octet-stream" | Out-Null
                        $success = $true
                    } catch {
                        Start-Sleep -Seconds ($attempt * 2)
                        $attempt++
                    }
                }
                if (-not $success) { throw "Failed chunk $($task.Index)" }
            }
        } finally {
            $fs.Dispose()
        }
    }

    # 4. Run Workers
    $pool = [RunspaceFactory]::CreateRunspacePool(1, $script:GlobalConcurrency)
    $pool.Open()
    $jobs = @()
    
    for ($i = 0; $i -lt $script:GlobalConcurrency; $i++) {
        $ps = [PowerShell]::Create()
        $ps.RunspacePool = $pool
        $ps.AddScript($workerScript) | Out-Null
        $ps.AddArgument($queue) | Out-Null
        $ps.AddArgument($FilePath) | Out-Null
        $ps.AddArgument($script:BaseUrl) | Out-Null
        $ps.AddArgument($script:Token) | Out-Null
        $ps.AddArgument($sessionIdEnc) | Out-Null
        $ps.AddArgument($totalSize) | Out-Null
        
        $jobs += [PSCustomObject]@{ Pipe = $ps; Result = $ps.BeginInvoke() }
    }

    # 5. Monitor
    while (($jobs | Where-Object { $_.Result.IsCompleted -eq $false }).Count -gt 0) {
        $remaining = $queue.Count
        $done = $partCount - $remaining
        $pct = 0
        if ($partCount -gt 0) { $pct = [Math]::Round(($done / $partCount) * 100, 1) }
        
        Write-Progress -Activity "Uploading $fileName" -Status "$pct% ($done/$partCount chunks)" -PercentComplete $pct
        Start-Sleep -Milliseconds 500
    }
    Write-Progress -Activity "Uploading $fileName" -Completed

    # 6. Cleanup & Error Check
    $failed = $false
    foreach ($job in $jobs) {
        try {
            $job.Pipe.EndInvoke($job.Result)
            if ($job.Pipe.HadErrors) {
                $failed = $true
                foreach ($e in $job.Pipe.Streams.Error) { Write-Host "Worker Error: $e" -ForegroundColor Red }
            }
        } catch {
            $failed = $true
            Write-Host "Worker Exception: $_" -ForegroundColor Red
        } finally {
            $job.Pipe.Dispose()
        }
    }
    $pool.Close()
    $pool.Dispose()

    if ($failed) { throw "Upload failed for $fileName" }

    # 7. Complete
    Invoke-ApiJson -Method "POST" -Path "/api/upload/$sessionIdEnc/complete" -Body @{} | Out-Null
    Write-Host "Completed: $fileName" -ForegroundColor Green
}

# --- MAIN SCRIPT EXECUTION ---

# Set Global Config for Functions
$script:GlobalConcurrency = $ConcurrentConnections
$script:GlobalChunkSizeMB = $ChunkSizeMB

Write-Host "Base URL (e.g., https://host):"
$script:BaseUrl = Read-Host
$script:BaseUrl = $script:BaseUrl.TrimEnd("/")
if (-not $script:BaseUrl) { throw "Base URL is required." }

$config = $null
try {
    $config = Invoke-RestMethod -Method "GET" -Uri "$script:BaseUrl/api/config" -ErrorAction Stop
} catch {
    $config = $null
}

$loginRequired = $false
if ($config -and $config.data) {
    if ($null -ne $config.data.login) { $loginRequired = [bool]$config.data.login }
}

$script:Token = $null
if ($loginRequired) {
    $username = Read-Host "Username"
    if (-not $username) { throw "Username required." }
    $secure = Read-Host "Password" -AsSecureString
    $password = Get-PlainText -Secure $secure
    $loginResp = Invoke-ApiJson -Method "POST" -Path "/api/user/login" -Body @{ username = $username; password = $password }
    $script:Token = $loginResp.data
    if (-not $script:Token) { throw "Login failed." }
} else {
    $username = Read-Host "Username (optional)"
    if ($username) {
        $secure = Read-Host "Password" -AsSecureString
        $password = Get-PlainText -Secure $secure
        $loginResp = Invoke-ApiJson -Method "POST" -Path "/api/user/login" -Body @{ username = $username; password = $password }
        $script:Token = $loginResp.data
        if (-not $script:Token) { throw "Login failed." }
    }
}

Write-Host "Local file or folder to upload:"
$localPath = Read-Host
if (-not (Test-Path -LiteralPath $localPath)) { throw "Path not found: $localPath" }

Write-Host "Remote directory path (e.g., / or /photos/2024):"
$remotePath = Read-Host
$remotePath = Trim-PathSlashes -Path $remotePath

$rootResp = Invoke-ApiJson -Method "GET" -Path "/api/directories"
$script:RootId = $rootResp.data.id
if (-not $script:RootId) { throw "Failed to fetch root directory." }

$script:DirCache = @{}
$fullLocal = (Resolve-Path -LiteralPath $localPath).ProviderPath

if (Test-Path -LiteralPath $fullLocal -PathType Container) {
    $base = $fullLocal.TrimEnd("\", "/")
    $files = Get-ChildItem -LiteralPath $base -File -Recurse
    foreach ($f in $files) {
        $rel = $f.FullName.Substring($base.Length).TrimStart("\", "/")
        $relDir = Split-Path -Parent $rel
        if ($relDir -eq "." -or [string]::IsNullOrWhiteSpace($relDir)) { $relDir = "" }
        $relDir = $relDir -replace "\\", "/"
        $remoteDir = Join-RemotePath -Left $remotePath -Right $relDir
        
        $dirId = Ensure-RemoteDir -Path $remoteDir
        Upload-File -FilePath $f.FullName -DirId $dirId
    }
} else {
    $dirId = Ensure-RemoteDir -Path $remotePath
    Upload-File -FilePath $fullLocal -DirId $dirId
}

Write-Host "All uploads completed." -ForegroundColor Green
