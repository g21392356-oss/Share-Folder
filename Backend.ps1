# PPC Share Explorer Backend
Add-Type -AssemblyName System.Web

# Get local IP for display
$localIp = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.InterfaceAlias -notmatch 'Loopback|Virtual' } | Select-Object -First 1).IPAddress
$port = 3000
$rootPath = "\\10.199.100.4\PPC Share"

# Helper to resolve and validate a subpath against the root
function Get-SafeFullPath {
    param([string]$subPath)
    # Combine the root and the subpath
    $combined = if ([string]::IsNullOrEmpty($subPath)) {
        $rootPath
    }
    else {
        # Use Path.Combine to handle backslashes correctly
        [System.IO.Path]::Combine($rootPath, $subPath)
    }
    # Get the full, canonical path (resolves .. and .)
    $fullPath = [System.IO.Path]::GetFullPath($combined)
    
    # Normalize for security check (case-insensitive, trim trailing slash)
    $normFull = $fullPath.TrimEnd('\').ToLower()
    $normRoot = ([System.IO.Path]::GetFullPath($rootPath)).TrimEnd('\').ToLower()
    
    if (-not $normFull.StartsWith($normRoot)) {
        Write-Host "SECURITY BLOCK: $normFull is outside $normRoot"
        return $null
    }
    return $fullPath
}

function Get-Files {
    param($subPath)
    $fullPath = Get-SafeFullPath -subPath $subPath
    if (-not $fullPath) {
        return @{ error = "Access Denied" }
    }
    if (-not (Test-Path -LiteralPath $fullPath -PathType Container)) {
        return @{ error = "Folder not found: $subPath" }
    }

    try {
        $items = Get-ChildItem -LiteralPath $fullPath -ErrorAction Stop
        $results = @()
        foreach ($item in $items) {
            # Build relative path (preserve backslashes)
            $rPath = if ($subPath) { "$subPath\$($item.Name)" } else { $item.Name }
            $results += @{
                name        = $item.Name
                isDirectory = $item.PSIsContainer
                size        = if ($item.PSIsContainer) { 0 } else { $item.Length }
                modified    = $item.LastWriteTime.ToString("yyyy-MM-ddTHH:mm:ss")
                path        = $rPath
            }
        }
        $crumbs = if ($subPath) { $subPath.Split('\', [System.StringSplitOptions]::RemoveEmptyEntries) } else { @() }
        return @{
            currentPath = $subPath
            breadcrumbs = $crumbs
            files       = @($results | Sort-Object @{Expression = "isDirectory"; Descending = $true }, @{Expression = "name"; Ascending = $true })
        }
    }
    catch {
        Write-Host "ERR GET-FILES: $($_.Exception.Message)"
        return @{ error = $_.Exception.Message }
    }
}

# Binary-safe Multipart Data Receiver (unchanged, but you may replace with a robust library)
function Receive-Multipart {
    param($request)
    $stream = $request.InputStream
    $len = $request.ContentLength64
    $buffer = New-Object byte[] $len
    $read = 0; while ($read -lt $len) { $r = $stream.Read($buffer, $read, $len - $read); if ($r -eq 0) { break }; $read += $r }

    function IndexOf {
        param($arr, $pattern, $offset) 
        for ($i = $offset; $i -le ($arr.Length - $pattern.Length); $i++) {
            $match = $true; for ($j = 0; $j -lt $pattern.Length; $j++) { if ($arr[$i + $j] -ne $pattern[$j]) { $match = $false; break } }; if ($match) { return $i }
        }
        return -1
    }

    $cType = $request.ContentType; if ($cType -notmatch 'boundary=(.*)') { return $null }
    $boundary = [System.Text.Encoding]::UTF8.GetBytes(("--" + $Matches[1].Split(";")[0].Trim()))
    
    $idx1 = IndexOf -arr $buffer -pattern $boundary -offset 0; if ($idx1 -eq -1) { return $null }
    $crlf2 = [byte[]](13, 10, 13, 10)
    $hStart = $idx1 + $boundary.Length + 2
    $hEnd = IndexOf -arr $buffer -pattern $crlf2 -offset $hStart; if ($hEnd -eq -1) { return $null }
    
    $hStr = [System.Text.Encoding]::UTF8.GetString($buffer[$hStart..($hEnd - 1)])
    $fM = [regex]::Match($hStr, 'filename="([^"]+)"')
    if ($fM.Success) {
        $dStart = $hEnd + 4
        $dEnd = (IndexOf -arr $buffer -pattern $boundary -offset $dStart) - 4
        if ($dEnd -le $dStart) { return $null }
        return @{ fileName = $fM.Groups[1].Value; bytes = $buffer[$dStart..$dEnd]; path = $request.QueryString["path"] }
    }
    return $null
}

$listener = New-Object System.Net.HttpListener
try {
    $prefixes = @("http://localhost:${port}/", "http://127.0.0.1:${port}/")
    if ($localIp) { $prefixes += "http://${localIp}:${port}/" }
    
    foreach ($p in $prefixes) { $listener.Prefixes.Add($p) }
    $listener.Start()
    Write-Host "PPC Share Explorer Server is RUNNING"
    Write-Host "Local: http://localhost:${port}/"
    Write-Host "Network: http://${localIp}:${port}/"
    Write-Host "Root Path: ${rootPath}"

    while ($listener.IsListening) {
        $context = $listener.GetContext()
        $request = $context.Request
        $response = $context.Response
        try {
            # CORS headers
            $response.Headers.Add("Access-Control-Allow-Origin", "*")
            $response.Headers.Add("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            $response.Headers.Add("Access-Control-Allow-Headers", "Content-Type")
            if ($request.HttpMethod -eq "OPTIONS") { $response.Close(); continue }

            $lPath = $request.Url.LocalPath.ToLower().TrimEnd('/')
            Write-Host "REQ: $($request.HttpMethod) $lPath"

            $resData = $null
            $isApi = $false

            if ($lPath -match "/api/files$") {
                $isApi = $true
                $rawPath = $request.QueryString["path"]
                $qPath = [System.Web.HttpUtility]::UrlDecode($rawPath)
                Write-Host "Files requested: path='$qPath'"
                $resData = Get-Files -subPath $qPath
            }
            elseif ($lPath -match "/api/create-folder$") {
                $isApi = $true
                $body = (New-Object System.IO.StreamReader($request.InputStream)).ReadToEnd() | ConvertFrom-Json
                $parent = if ($body.parentPath) { $body.parentPath } else { "" }
                $newFolderName = $body.folderName
                $fullParent = Get-SafeFullPath -subPath $parent
                if (-not $fullParent) {
                    $resData = @{ error = "Access Denied" }
                }
                else {
                    $target = [System.IO.Path]::Combine($fullParent, $newFolderName)
                    if (-not (Test-Path $target)) {
                        New-Item -ItemType Directory -Path $target -Force | Out-Null
                        $resData = @{ success = $true }
                    }
                    else {
                        $resData = @{ error = "Folder already exists" }
                    }
                }
            }
            elseif ($lPath -match "/api/rename$") {
                $isApi = $true
                $body = (New-Object System.IO.StreamReader($request.InputStream)).ReadToEnd() | ConvertFrom-Json
                $oldFull = Get-SafeFullPath -subPath $body.oldPath
                if (-not $oldFull) {
                    $resData = @{ error = "Access Denied" }
                }
                else {
                    $parent = Split-Path $oldFull -Parent
                    $newFull = [System.IO.Path]::Combine($parent, $body.newName)
                    if (Test-Path $newFull) {
                        $resData = @{ error = "Destination already exists" }
                    }
                    else {
                        Rename-Item -LiteralPath $oldFull -NewName $body.newName -Force
                        $resData = @{ success = $true }
                    }
                }
            }
            elseif ($lPath -match "/api/upload$") {
                $isApi = $true
                $file = Receive-Multipart -request $request
                if ($file -and $file.bytes) {
                    $targetDir = Get-SafeFullPath -subPath $file.path
                    if (-not $targetDir) {
                        $resData = @{ error = "Access Denied" }
                    }
                    else {
                        $targetFile = [System.IO.Path]::Combine($targetDir, $file.fileName)
                        [System.IO.File]::WriteAllBytes($targetFile, $file.bytes)
                        $resData = @{ success = $true }
                    }
                }
                else {
                    $resData = @{ error = "Upload parse error" }
                }
            }
            elseif ($lPath -match "/api/view$") {
                $isApi = $true
                $reqPath = $request.QueryString["path"]
                $fullFile = Get-SafeFullPath -subPath $reqPath
                if ($fullFile -and (Test-Path $fullFile -PathType Leaf)) {
                    # For certain file types, force download
                    $ext = [System.IO.Path]::GetExtension($fullFile).ToLower()
                    if ($ext -in '.xlsx', '.xls', '.docx', '.doc', '.pbix', '.zip') {
                        $response.Headers.Add("Content-Disposition", "attachment; fileName=`"$([System.IO.Path]::GetFileName($fullFile))`"")
                    }
                    $s = New-Object System.IO.FileStream($fullFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                    try {
                        $response.ContentLength64 = $s.Length
                        $s.CopyTo($response.OutputStream)
                    }
                    finally {
                        $s.Close()
                        $s.Dispose()
                    }
                    $response.Close()
                    continue
                }
                else {
                    $response.StatusCode = 404
                    $resData = @{ error = "File not found" }
                }
            }
            else {
                # Serve static index.html
                $htmlPath = Join-Path $PWD "index.html"
                if (Test-Path $htmlPath) {
                    $html = [System.IO.File]::ReadAllText($htmlPath)
                    $buf = [System.Text.Encoding]::UTF8.GetBytes($html)
                    $response.ContentType = "text/html"
                    $response.OutputStream.Write($buf, 0, $buf.Length)
                }
                else {
                    $response.StatusCode = 404
                    $buf = [System.Text.Encoding]::UTF8.GetBytes("index.html not found")
                    $response.OutputStream.Write($buf, 0, $buf.Length)
                }
                $response.Close()
                continue
            }

            # Send JSON response for API endpoints
            if ($isApi) {
                if ($null -eq $resData) { $resData = @{ error = "Unknown error" } }
                $buf = [System.Text.Encoding]::UTF8.GetBytes(($resData | ConvertTo-Json -Depth 5 -Compress))
                $response.ContentType = "application/json"
                $response.ContentLength64 = $buf.Length
                $response.OutputStream.Write($buf, 0, $buf.Length)
                $response.Close()
            }
        }
        catch {
            Write-Host "ERR: $($_.Exception.Message)"
            if ($null -ne $response) {
                try {
                    $eBuf = [System.Text.Encoding]::UTF8.GetBytes((@{ error = $_.Exception.Message } | ConvertTo-Json))
                    $response.StatusCode = 500
                    $response.ContentType = "application/json"
                    $response.OutputStream.Write($eBuf, 0, $eBuf.Length)
                    $response.Close()
                }
                catch {}
            }
        }
    }
}
catch {
    Write-Host "FATAL ERROR: $($_.Exception.Message)"
}
finally {
    if ($listener.IsListening) { $listener.Stop() }
}