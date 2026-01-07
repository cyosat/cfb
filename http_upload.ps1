#requires -Version 5.1
$ErrorActionPreference = "Stop"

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
    if ($null -eq $Path) {
        return ""
    }
    return $Path.Trim().Trim("/")
}

function Join-RemotePath {
    param([string]$Left, [string]$Right)
    if ([string]::IsNullOrWhiteSpace($Left)) {
        return $Right
    }
    if ([string]::IsNullOrWhiteSpace($Right)) {
        return $Left
    }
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
        if ([string]::IsNullOrWhiteSpace($seg)) {
            continue
        }
        $currentPath = if ($currentPath) { "$currentPath/$seg" } else { $seg }
        if ($script:DirCache.ContainsKey($currentPath)) {
            $currentId = $script:DirCache[$currentPath]
            continue
        }
        $dir = Get-Directory -Id $currentId
        $files = @()
        if ($dir -and $dir.files) {
            $files = $dir.files
        }
        $child = $files | Where-Object { $_.dir -eq $true -and $_.name -eq $seg } | Select-Object -First 1
        if ($null -eq $child) {
            $resp = Invoke-ApiJson -Method "POST" -Path "/api/directories/" -Body @{ name = $seg; parent = $currentId }
            $childId = $resp.data.id
            if (-not $childId) {
                throw "Failed to create directory: $currentPath"
            }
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
    $initResp = Invoke-ApiJson -Method "POST" -Path "/api/upload/init" -Body @{
        target_dir_id = $DirId
        name          = $fileName
    }
    $sessionId = $null
    if ($initResp.session_id) {
        $sessionId = $initResp.session_id
    } elseif ($initResp.data -and $initResp.data.session_id) {
        $sessionId = $initResp.data.session_id
    }
    if (-not $sessionId) {
        throw "Failed to init upload for $fileName"
    }
    $sessionIdEnc = [System.Uri]::EscapeDataString($sessionId)

    $fs = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try {
        $size = $fs.Length
        $offset = [int64]0
        $chunkIndex = 0
        Write-Host "Uploading: $FilePath ($size bytes)"

        while ($offset -lt $size) {
            $remain = $size - $offset
            $partSize = [int64][Math]::Min($script:ChunkSize, $remain)
            $partSizeInt = [int]$partSize
            $buffer = New-Object byte[] $partSizeInt
            $fs.Seek($offset, [System.IO.SeekOrigin]::Begin) | Out-Null
            $read = $fs.Read($buffer, 0, $partSizeInt)
            if ($read -le 0) {
                throw "Failed to read file chunk."
            }
            if ($read -ne $partSizeInt) {
                $trimmed = New-Object byte[] $read
                [System.Array]::Copy($buffer, 0, $trimmed, 0, $read)
                $buffer = $trimmed
            }
            $end = $offset + $read - 1

            $attempt = 1
            $success = $false
            while ($attempt -le 3 -and -not $success) {
                Write-Host ("Chunk {0} offset {1}-{2}" -f ($chunkIndex + 1), $offset, $end)
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                try {
                    $headers = @{
                        "Content-Range" = "bytes $offset-$end/$size"
                    }
                    if ($script:Token) {
                        $headers["Authorization"] = "Bearer $script:Token"
                    }
                    $uri = "$script:BaseUrl/api/upload/$sessionIdEnc"
                    $resp = Invoke-RestMethod -Method "POST" -Uri $uri -Headers $headers -ContentType "application/octet-stream" -Body $buffer -ErrorAction Stop
                    $sw.Stop()

                    $newSize = $null
                    if ($resp.size) {
                        $newSize = [int64]$resp.size
                    } elseif ($resp.data -and $resp.data.size) {
                        $newSize = [int64]$resp.data.size
                    }
                    if ($newSize -and $newSize -gt $offset) {
                        $offset = $newSize
                    } else {
                        $offset += $read
                    }

                    $pct = [int]([Math]::Floor(($offset * 100.0) / $size))
                    $speed = 0
                    if ($sw.Elapsed.TotalSeconds -gt 0) {
                        $speed = $read / $sw.Elapsed.TotalSeconds
                    }
                    $speedStr = "{0:N2} MB/s" -f ($speed / 1MB)
                    Write-Progress -Activity "Uploading $fileName" -Status "$pct% ($offset/$size) $speedStr" -PercentComplete $pct
                    $success = $true
                } catch {
                    $sw.Stop()
                    Write-Host "Chunk failed (attempt $attempt) for $fileName. Retrying..."
                    Start-Sleep -Seconds (2 * $attempt)
                    $attempt++
                }
            }

            if (-not $success) {
                throw "Upload failed for $FilePath"
            }
            $chunkIndex++
        }
    } finally {
        $fs.Dispose()
    }

    Invoke-ApiJson -Method "POST" -Path "/api/upload/$sessionIdEnc/complete" -Body @{} | Out-Null
    Write-Host "Completed: $FilePath"
}

Write-Host "Base URL (e.g., https://host):"
$script:BaseUrl = Read-Host
$script:BaseUrl = $script:BaseUrl.TrimEnd("/")
if (-not $script:BaseUrl) {
    throw "Base URL is required."
}

$config = $null
try {
    $config = Invoke-RestMethod -Method "GET" -Uri "$script:BaseUrl/api/config" -ErrorAction Stop
} catch {
    $config = $null
}

$loginRequired = $false
$chunkSize = 10MB
if ($config -and $config.data) {
    if ($null -ne $config.data.login) {
        $loginRequired = [bool]$config.data.login
    }
    if ($null -ne $config.data.chunk_size -and [int64]$config.data.chunk_size -gt 0) {
        $chunkSize = [int64]$config.data.chunk_size
    }
}

$script:Token = $null
if ($loginRequired) {
    $username = Read-Host "Username"
    if (-not $username) {
        throw "Username required for this server."
    }
    $secure = Read-Host "Password" -AsSecureString
    $password = Get-PlainText -Secure $secure
    $loginResp = Invoke-ApiJson -Method "POST" -Path "/api/user/login" -Body @{ username = $username; password = $password }
    $script:Token = $loginResp.data
    if (-not $script:Token) {
        throw "Login failed."
    }
} else {
    $username = Read-Host "Username (leave blank if not needed)"
    if ($username) {
        $secure = Read-Host "Password" -AsSecureString
        $password = Get-PlainText -Secure $secure
        $loginResp = Invoke-ApiJson -Method "POST" -Path "/api/user/login" -Body @{ username = $username; password = $password }
        $script:Token = $loginResp.data
        if (-not $script:Token) {
            throw "Login failed."
        }
    }
}

Write-Host "Local file or folder to upload:"
$localPath = Read-Host
if (-not (Test-Path -LiteralPath $localPath)) {
    throw "Path not found: $localPath"
}

Write-Host "Remote directory path (e.g., / or /photos/2024):"
$remotePath = Read-Host
$remotePath = Trim-PathSlashes -Path $remotePath

$script:ChunkSize = [int64]$chunkSize
$safeLimit = 95MB
if ($script:ChunkSize -le 0) {
    $script:ChunkSize = 10MB
}
if ($script:ChunkSize -gt $safeLimit) {
    $script:ChunkSize = $safeLimit
}

$rootResp = Invoke-ApiJson -Method "GET" -Path "/api/directories"
$script:RootId = $rootResp.data.id
if (-not $script:RootId) {
    throw "Failed to fetch root directory."
}

$script:DirCache = @{}

$fullLocal = (Resolve-Path -LiteralPath $localPath).ProviderPath
if (Test-Path -LiteralPath $fullLocal -PathType Container) {
    $base = $fullLocal.TrimEnd("\", "/")
    $files = Get-ChildItem -LiteralPath $base -File -Recurse
    foreach ($f in $files) {
        $rel = $f.FullName.Substring($base.Length).TrimStart("\", "/")
        $relDir = Split-Path -Parent $rel
        if ($relDir -eq "." -or [string]::IsNullOrWhiteSpace($relDir)) {
            $relDir = ""
        }
        $relDir = $relDir -replace "\\", "/"
        $remoteDir = Join-RemotePath -Left $remotePath -Right $relDir
        $dirId = Ensure-RemoteDir -Path $remoteDir
        Upload-File -FilePath $f.FullName -DirId $dirId
    }
} else {
    $dirId = Ensure-RemoteDir -Path $remotePath
    Upload-File -FilePath $fullLocal -DirId $dirId
}

Write-Host "All uploads completed."
