# Local Storage Assistant 1.0 - Windows PowerShell 5.1
# Zero external dependencies. Local loopback only with per-session token.
param(
    [switch]$NoBrowser,
    [int]$PreferredPort = 0
)
$ErrorActionPreference = 'Stop'
$ErrorLog = Join-Path $env:TEMP 'LocalStorageAssistant-startup-error.log'
$AppVersion = '1.0.0'

function Write-StartupError {
    param([string]$Message)
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    try { Add-Content -LiteralPath $ErrorLog -Value "[$stamp] $Message" -Encoding UTF8 } catch {}
    Write-Host ''
    Write-Host 'STARTUP ERROR:' -ForegroundColor Red
    Write-Host $Message -ForegroundColor Red
    Write-Host "Details saved to: $ErrorLog" -ForegroundColor Yellow
}

function Format-Size {
    param([long]$Bytes)
    if ($Bytes -le 0) { return '0 B' }
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:N1} KB' -f ($Bytes / 1KB) }
    return "$Bytes B"
}

function Get-DriveStats {
    try {
        $sysLetter = if ($env:SystemDrive) { ($env:SystemDrive.TrimEnd('\') -replace ':$', '') } else { 'C' }
        $d = [System.IO.DriveInfo]::new($sysLetter)
        $total = [long]$d.TotalSize
        $free = [long]$d.AvailableFreeSpace
        $used = $total - $free
        $pct = if ($total -gt 0) { [math]::Round(($used / $total) * 100, 1) } else { 0 }
        return @{
            drive      = "${sysLetter}:"
            letter     = $sysLetter
            totalBytes = $total
            freeBytes  = $free
            usedBytes  = $used
            totalGB    = [math]::Round($total / 1GB, 2)
            freeGB     = [math]::Round($free / 1GB, 2)
            usedGB     = [math]::Round($used / 1GB, 2)
            usedPct    = $pct
        }
    } catch {
        $sysLetter = if ($env:SystemDrive) { ($env:SystemDrive.TrimEnd('\') -replace ':$', '') } else { 'C' }
        return @{
            drive = "${sysLetter}:"; letter = $sysLetter; totalBytes = 0; freeBytes = 0; usedBytes = 0
            totalGB = 0; freeGB = 0; usedGB = 0; usedPct = 0
        }
    }
}

function Test-IsAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $p = New-Object Security.Principal.WindowsPrincipal($id)
        return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Get-HistoryFile {
    $dir = Join-Path $env:LOCALAPPDATA 'LocalStorageAssistant'
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    return (Join-Path $dir 'history.json')
}

function Read-HistoryEntries {
    $hf = Get-HistoryFile
    if (-not (Test-Path -LiteralPath $hf -PathType Leaf)) { return @() }
    try {
        $raw = [System.IO.File]::ReadAllText($hf, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $parsed = $raw | ConvertFrom-Json
        if ($null -eq $parsed) { return @() }
        if ($parsed -is [System.Array]) {
            return @($parsed)
        }
        return @($parsed)
    } catch {
        return @()
    }
}

function Write-HistoryEntries {
    param([object[]]$Entries)
    $hf = Get-HistoryFile
    $tmp = "$hf.tmp"
    $json = ConvertTo-Json -InputObject @($Entries) -Depth 6 -Compress
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $hf -Force
}

function Add-HistoryEntry {
    param(
        [int]$Level,
        [long]$FreedBytes,
        [long]$DriveDeltaBytes,
        [object[]]$Items,
        [string]$DateOverride = ''
    )
    if ($FreedBytes -le 0 -and $DriveDeltaBytes -le 0) { return }
    $existing = @(Read-HistoryEntries)
    $now = if ($DateOverride) {
        try { [datetime]::Parse($DateOverride) } catch { Get-Date }
    } else { Get-Date }
    $entry = [ordered]@{
        id              = [guid]::NewGuid().ToString('N').Substring(0, 12)
        timestamp       = $now.ToString('o')
        dateLabel       = $now.ToString('yyyy-MM-dd HH:mm')
        level           = $Level
        freedBytes      = [long]$FreedBytes
        driveDeltaBytes = [long]$DriveDeltaBytes
        items           = @($Items)
    }
    $merged = @($entry) + $existing
    if ($merged.Count -gt 500) { $merged = @($merged | Select-Object -First 500) }
    Write-HistoryEntries -Entries $merged
}

function Send-Response {
    param(
        [System.Net.HttpListenerResponse]$Response,
        [int]$StatusCode,
        [string]$ContentType,
        [byte[]]$Bytes
    )
    try {
        $Response.StatusCode = $StatusCode
        $Response.ContentType = $ContentType
        $Response.Headers['Cache-Control'] = 'no-store, no-cache, must-revalidate'
        $Response.Headers['X-Content-Type-Options'] = 'nosniff'
        $Response.ContentLength64 = $Bytes.Length
        $Response.OutputStream.Write($Bytes, 0, $Bytes.Length)
    } catch {
        # Client disconnected mid-response; ignore safely.
    } finally {
        try { $Response.Close() } catch {}
    }
}

function Send-Json {
    param(
        [System.Net.HttpListenerResponse]$Response,
        [int]$StatusCode,
        $Object
    )
    $json = ConvertTo-Json -InputObject $Object -Depth 10 -Compress
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($json)
    Send-Response -Response $Response -StatusCode $StatusCode -ContentType 'application/json; charset=utf-8' -Bytes $bytes
}

function Read-JsonBody {
    param([System.Net.HttpListenerRequest]$Request)
    $sr = $null
    try {
        $enc = if ($Request.ContentEncoding) { $Request.ContentEncoding } else { [System.Text.Encoding]::UTF8 }
        $sr = New-Object System.IO.StreamReader($Request.InputStream, $enc)
        $raw = $sr.ReadToEnd()
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json)
    } catch {
        return $null
    } finally {
        if ($sr) { try { $sr.Close() } catch {} }
    }
}

function Remove-FileSafe {
    param([string]$FilePath)
    $result = @{ deleted = $false; bytes = [long]0; locked = $false }
    try {
        $fi = New-Object System.IO.FileInfo($FilePath)
        if (-not $fi.Exists) { return $result }
        $size = [long]$fi.Length
        if (($fi.Attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
            try { $fi.Attributes = $fi.Attributes -band (-bnot [System.IO.FileAttributes]::ReadOnly) } catch {}
        }
        $fi.Delete()
        $result.deleted = $true
        $result.bytes = $size
    } catch [System.UnauthorizedAccessException] {
        $result.locked = $true
    } catch [System.IO.IOException] {
        $result.locked = $true
    } catch {
        $result.locked = $true
    }
    return $result
}

function Remove-FolderContentsSafe {
    param(
        [string]$RootPath,
        [bool]$UseAgeFilter = $false,
        [datetime]$Cutoff = [datetime]::MinValue,
        [bool]$RemoveRoot = $false,
        [hashtable]$Progress = $null,
        [string]$ItemLabel = ''
    )
    [long]$deleted = 0
    [long]$skipped = 0
    [long]$failed = 0
    [long]$bytesFreed = 0
    [long]$baseDel = if ($Progress) { [long]$Progress.BaseDeleted } else { [long]0 }
    [long]$baseSkip = if ($Progress) { [long]$Progress.BaseSkipped } else { [long]0 }
    [long]$baseFail = if ($Progress) { [long]$Progress.BaseFailed } else { [long]0 }
    [long]$baseBytes = if ($Progress) { [long]$Progress.BaseBytes } else { [long]0 }
    [long]$opsSinceUpdate = 0

    if (-not (Test-Path -LiteralPath $RootPath -PathType Container)) {
        return @{ deleted = 0; skipped = 0; failed = 0; bytesFreed = [long]0 }
    }

    # Walk with explicit stack so we skip reparse points (junctions) safely.
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $dirsToClean = New-Object 'System.Collections.Generic.List[string]'
    $stack.Push($RootPath)

    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        try {
            $di = New-Object System.IO.DirectoryInfo($dir)
            if (($di.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0 -and $dir -ne $RootPath) {
                continue
            }
            if ($dir -ne $RootPath) { [void]$dirsToClean.Add($dir) }
        } catch {
            $failed++
            continue
        }

        try {
            foreach ($file in $di.EnumerateFiles()) {
                if ($UseAgeFilter -and $file.LastWriteTime -ge $Cutoff) {
                    $skipped++
                    $opsSinceUpdate++
                } else {
                    $size = [long]0
                    try { $size = [long]$file.Length } catch {}
                    try {
                        if (($file.Attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
                            try { $file.Attributes = $file.Attributes -band (-bnot [System.IO.FileAttributes]::ReadOnly) } catch {}
                        }
                        $file.Delete()
                        $deleted++
                        $bytesFreed += $size
                    } catch {
                        $failed++
                    }
                    $opsSinceUpdate++
                }
                if ($Progress -and $opsSinceUpdate -ge 64) {
                    $opsSinceUpdate = 0
                    $Progress.FilesDeleted = $baseDel + $deleted
                    $Progress.FilesSkipped = $baseSkip + $skipped
                    $Progress.FilesFailed  = $baseFail + $failed
                    $Progress.BytesFreed   = $baseBytes + $bytesFreed
                    $Progress.Current      = "Deleting $ItemLabel — $('{0:N0}' -f ($deleted)) files removed ($(Format-Size $bytesFreed))"
                }
            }
        } catch {
            # Access denied listing files in this subfolder
            $failed++
        }

        try {
            foreach ($sub in $di.EnumerateDirectories()) {
                try {
                    if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                        $stack.Push($sub.FullName)
                    }
                } catch {}
            }
        } catch {}
    }

    # Remove empty subdirectories deepest-first
    if ($Progress -and $dirsToClean.Count -gt 50) {
        $Progress.Current = "Removing empty folders in $ItemLabel ($($dirsToClean.Count) checked)…"
    }
    for ($i = $dirsToClean.Count - 1; $i -ge 0; $i--) {
        $d = $dirsToClean[$i]
        try {
            $di2 = New-Object System.IO.DirectoryInfo($d)
            if ($di2.Exists) {
                $hasAny = $false
                foreach ($entry in $di2.EnumerateFileSystemInfos()) { $hasAny = $true; break }
                if (-not $hasAny) {
                    if (($di2.Attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
                        try { $di2.Attributes = $di2.Attributes -band (-bnot [System.IO.FileAttributes]::ReadOnly) } catch {}
                    }
                    $di2.Delete($false)
                }
            }
        } catch {}
    }

    if ($RemoveRoot) {
        try {
            $ri = New-Object System.IO.DirectoryInfo($RootPath)
            if ($ri.Exists) {
                $hasAny = $false
                foreach ($entry in $ri.EnumerateFileSystemInfos()) { $hasAny = $true; break }
                if (-not $hasAny) { $ri.Delete($false) }
            }
        } catch {}
    }

    if ($Progress) {
        $Progress.FilesDeleted = $baseDel + $deleted
        $Progress.FilesSkipped = $baseSkip + $skipped
        $Progress.FilesFailed  = $baseFail + $failed
        $Progress.BytesFreed   = $baseBytes + $bytesFreed
    }

    return @{
        deleted    = $deleted
        skipped    = $skipped
        failed     = $failed
        bytesFreed = $bytesFreed
    }
}

# Compile tiny built-in C# directory scanner (3-5x faster than PowerShell loops, instant cancel, live counts)
if (-not ('LSA.FastScanner' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.IO;
namespace LSA {
    public struct DirStats {
        public bool Exists;
        public long Bytes;
        public long Files;
        public long OldBytes;
        public long OldFiles;
        public long NewBytes;
        public long NewFiles;
    }
    public struct LargeFileInfo {
        public string Name;
        public string FullPath;
        public long Bytes;
        public string Modified;
    }
    public static class FastScanner {
        public static volatile bool Cancel = false;
        public static long LiveFiles = 0;
        public static long LiveBytes = 0;

        public static void ResetLive() {
            System.Threading.Interlocked.Exchange(ref LiveFiles, 0);
            System.Threading.Interlocked.Exchange(ref LiveBytes, 0);
        }

        public static DirStats Measure(string root, bool withAge, long cutoffTicks) {
            DirStats r = new DirStats();
            if (!Directory.Exists(root)) return r;
            r.Exists = true;
            var stack = new Stack<string>();
            stack.Push(root);
            while (stack.Count > 0 && !Cancel) {
                string cur = stack.Pop();
                DirectoryInfo di;
                try { di = new DirectoryInfo(cur); } catch { continue; }
                try {
                    if ((di.Attributes & FileAttributes.ReparsePoint) != 0 && !string.Equals(cur, root, StringComparison.OrdinalIgnoreCase))
                        continue;
                    foreach (var f in di.EnumerateFiles()) {
                        if (Cancel) break;
                        try {
                            long len = f.Length;
                            r.Bytes += len;
                            r.Files++;
                            if ((r.Files & 255) == 0) {
                                System.Threading.Interlocked.Exchange(ref LiveFiles, r.Files);
                                System.Threading.Interlocked.Exchange(ref LiveBytes, r.Bytes);
                            }
                            if (withAge) {
                                if (f.LastWriteTime.Ticks < cutoffTicks) { r.OldBytes += len; r.OldFiles++; }
                                else { r.NewBytes += len; r.NewFiles++; }
                            }
                        } catch {}
                    }
                    foreach (var s in di.EnumerateDirectories()) {
                        try {
                            if ((s.Attributes & FileAttributes.ReparsePoint) == 0) stack.Push(s.FullName);
                        } catch {}
                    }
                } catch {}
            }
            System.Threading.Interlocked.Exchange(ref LiveFiles, r.Files);
            System.Threading.Interlocked.Exchange(ref LiveBytes, r.Bytes);
            return r;
        }

        public static List<LargeFileInfo> FindLargeFiles(string[] roots, long minBytes) {
            var results = new List<LargeFileInfo>();
            foreach (var root in roots) {
                if (Cancel || !Directory.Exists(root)) continue;
                var stack = new Stack<string>();
                stack.Push(root);
                while (stack.Count > 0 && !Cancel) {
                    string cur = stack.Pop();
                    DirectoryInfo di;
                    try { di = new DirectoryInfo(cur); } catch { continue; }
                    try {
                        if ((di.Attributes & FileAttributes.ReparsePoint) != 0 && !string.Equals(cur, root, StringComparison.OrdinalIgnoreCase))
                            continue;
                        foreach (var f in di.EnumerateFiles()) {
                            if (Cancel) break;
                            try {
                                if (f.Length >= minBytes) {
                                    results.Add(new LargeFileInfo {
                                        Name = f.Name,
                                        FullPath = f.FullName,
                                        Bytes = f.Length,
                                        Modified = f.LastWriteTime.ToString("yyyy-MM-dd")
                                    });
                                }
                            } catch {}
                        }
                        foreach (var s in di.EnumerateDirectories()) {
                            try {
                                if ((s.Attributes & FileAttributes.ReparsePoint) == 0) stack.Push(s.FullName);
                            } catch {}
                        }
                    } catch {}
                }
            }
            return results;
        }
    }
}
"@
}

# Background scan scriptblock executed inside a Runspace (no Start-Job / ConvertFrom-Json bugs!)
$ScanScriptBlock = {
    param(
        [hashtable]$State,
        [int[]]$RequestedLevels,
        [string]$TempMode,
        [bool]$IsAdmin
    )

    function _FmtSize([long]$b) {
        if ($b -le 0) { return '0 B' }
        if ($b -ge 1GB) { return '{0:N2} GB' -f ($b / 1GB) }
        if ($b -ge 1MB) { return '{0:N1} MB' -f ($b / 1MB) }
        if ($b -ge 1KB) { return '{0:N1} KB' -f ($b / 1KB) }
        return "$b B"
    }

    function _MeasureDir([string]$root, [hashtable]$st, [bool]$withAge = $false, [datetime]$cutoff = [datetime]::MinValue) {
        [LSA.FastScanner]::ResetLive()
        $ticks = if ($withAge) { $cutoff.Ticks } else { [long]0 }
        $r = [LSA.FastScanner]::Measure($root, $withAge, $ticks)
        return @{
            exists   = [bool]$r.Exists
            bytes    = [long]$r.Bytes
            files    = [long]$r.Files
            oldBytes = [long]$r.OldBytes
            oldFiles = [long]$r.OldFiles
            newBytes = [long]$r.NewBytes
            newFiles = [long]$r.NewFiles
        }
    }

    function _AddItem([hashtable]$st, [int]$level, [hashtable]$item) {
        $st.Targets[$item.id] = @{
            id          = $item.id
            level       = $level
            name        = $item.name
            path        = $item.path
            kind        = $item.kind
            canClean    = [bool]$item.canClean
            packageName = $item.packageName
            removeRoot  = [bool]$item.removeRoot
        }
        $lvKey = "L$level"
        [void]$st.Levels[$lvKey].items.Add($item)
        if ($item.canClean -and $item.exists) {
            $st.Levels[$lvKey].reclaimableBytes = [long]$st.Levels[$lvKey].reclaimableBytes + [long]$item.bytes
        }
    }

    function _Step([hashtable]$st, [string]$msg) {
        $st.Current = $msg
        $st.Completed = [int]$st.Completed + 1
    }

    function _GetActiveAvdInfo {
        $avdDir = Join-Path $env:USERPROFILE '.android\avd'
        $result = @{} # key: normalized sysdir fragment or api tag, val: list of AVD names
        if (-not (Test-Path -LiteralPath $avdDir -PathType Container)) { return $result }
        $inis = Get-ChildItem -LiteralPath $avdDir -Filter '*.ini' -File -ErrorAction SilentlyContinue
        foreach ($ini in $inis) {
            $avdName = $ini.BaseName
            $lines = @(Get-Content -LiteralPath $ini.FullName -ErrorAction SilentlyContinue)
            $avdPath = $null
            $targetTag = $null
            foreach ($ln in $lines) {
                if ($ln -match '^path=(.+)$') { $avdPath = $matches[1].Trim() }
                if ($ln -match '^target=(.+)$') { $targetTag = $matches[1].Trim() }
            }
            if ($targetTag) {
                $k = $targetTag.ToLowerInvariant()
                if (-not $result.ContainsKey($k)) { $result[$k] = New-Object 'System.Collections.Generic.List[string]' }
                if (-not $result[$k].Contains($avdName)) { [void]$result[$k].Add($avdName) }
            }
            if ($avdPath) {
                $cfg = Join-Path $avdPath 'config.ini'
                if (Test-Path -LiteralPath $cfg -PathType Leaf) {
                    $cfgLines = @(Get-Content -LiteralPath $cfg -ErrorAction SilentlyContinue)
                    foreach ($cl in $cfgLines) {
                        if ($cl -match '^image\.sysdir\.1=(.+)$') {
                            $norm = $matches[1].Trim().Replace('\', '/').TrimEnd('/').ToLowerInvariant()
                            if (-not $result.ContainsKey($norm)) { $result[$norm] = New-Object 'System.Collections.Generic.List[string]' }
                            if (-not $result[$norm].Contains($avdName)) { [void]$result[$norm].Add($avdName) }
                            # Also capture android-XX folder name
                            if ($norm -match 'system-images/(android-[^/]+)') {
                                $api = $matches[1].ToLowerInvariant()
                                if (-not $result.ContainsKey($api)) { $result[$api] = New-Object 'System.Collections.Generic.List[string]' }
                                if (-not $result[$api].Contains($avdName)) { [void]$result[$api].Add($avdName) }
                            }
                        }
                    }
                }
            }
        }
        return $result
    }

    $st = $State
    try {
        $LocalApp = $env:LOCALAPPDATA
        $UserHome = $env:USERPROFILE
        $Cutoff24 = (Get-Date).AddHours(-24)

        $totalSteps = 0
        if ($RequestedLevels -contains 1) { $totalSteps += 6 }
        if ($RequestedLevels -contains 2) { $totalSteps += 6 }
        if ($RequestedLevels -contains 3) { $totalSteps += 4 }
        if ($RequestedLevels -contains 4) { $totalSteps += 3 }
        if ($totalSteps -lt 1) { $totalSteps = 1 }
        $st.Total = $totalSteps
        $st.Completed = 0

        # Clear only requested levels so single-card scans preserve other cards
        foreach ($lv in $RequestedLevels) {
            $lvKey = "L$lv"
            $st.Levels[$lvKey] = [hashtable]::Synchronized(@{
                level            = $lv
                state            = 'scanning'
                items            = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
                reclaimableBytes = [long]0
                lastScanned      = $null
                auditFolders     = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
                auditFiles       = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
                auditPackages    = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
            })
            # Remove previous targets belonging to this level
            $oldKeys = @($st.Targets.Keys | Where-Object { $st.Targets[$_].level -eq $lv })
            foreach ($k in $oldKeys) { $st.Targets.Remove($k) }
        }

        # ==============================================================
        # LEVEL 1: Quick & Safe Caches
        # ==============================================================
        if (($RequestedLevels -contains 1) -and -not $st.CancelRequested) {
            $st.Current = "Level 1: Scanning Windows Temp ($env:TEMP)"
            $tm = _MeasureDir -root $env:TEMP -st $st -withAge $true -cutoff $Cutoff24
            $useAll = ($TempMode -eq 'all')
            $eligBytes = if ($useAll) { $tm.bytes } else { $tm.oldBytes }
            $eligFiles = if ($useAll) { $tm.files } else { $tm.oldFiles }
            $tempNote = if ($useAll) {
                "$($tm.files) unlocked-eligible files (includes $($tm.newFiles) recent files, $(_FmtSize $tm.newBytes)). Locked files are skipped safely."
            } else {
                "$($tm.oldFiles) files older than 24h ($(_FmtSize $tm.oldBytes)) eligible. $($tm.newFiles) recent files ($(_FmtSize $tm.newBytes)) kept safe."
            }
            _AddItem -st $st -level 1 -item @{
                id             = 'user-temp'
                name           = 'Windows User Temp'
                path           = $env:TEMP
                kind           = 'temp'
                exists         = $tm.exists
                bytes          = [long]$eligBytes
                totalBytes     = [long]$tm.bytes
                size           = _FmtSize $eligBytes
                totalSize      = _FmtSize $tm.bytes
                files          = [long]$eligFiles
                oldBytes       = [long]$tm.oldBytes
                oldFiles       = [long]$tm.oldFiles
                newBytes       = [long]$tm.newBytes
                newFiles       = [long]$tm.newFiles
                badge          = if ($useAll) { 'All unlocked' } else { '> 24h only' }
                badgeTone      = 'safe'
                description    = $tempNote
                canClean       = ($tm.exists -and $eligFiles -gt 0)
                defaultChecked = ($tm.exists -and $eligBytes -gt 0)
                removeRoot     = $false
                packageName    = $null
            }
            _Step -st $st -msg 'Level 1: Checking Recycle Bin'

            # Recycle Bin (OS drive)
            $osLetter = if ($env:SystemDrive) { ($env:SystemDrive.TrimEnd('\') -replace ':$', '') } else { 'C' }
            $osRoot = "${osLetter}:\"
            [long]$rbBytes = 0
            [long]$rbCount = 0
            try {
                $sh = New-Object -ComObject Shell.Application
                $rb = $sh.Namespace(0xA)
                if ($rb) {
                    foreach ($it in $rb.Items()) {
                        try {
                            $p = $it.Path
                            if (-not $p -or $p -like "${osRoot}*") {
                                $rbCount++
                                $rbBytes += [long]$it.Size
                            }
                        } catch {}
                    }
                }
            } catch {}
            _AddItem -st $st -level 1 -item @{
                id             = 'recycle-bin'
                name           = "Recycle Bin (Drive ${osLetter}:)"
                path           = "${osRoot}`$Recycle.Bin"
                kind           = 'recycle-bin'
                exists         = $true
                bytes          = [long]$rbBytes
                totalBytes     = [long]$rbBytes
                size           = if ($rbCount -gt 0) { _FmtSize $rbBytes } else { '0 B' }
                files          = $rbCount
                badge          = 'Safe'
                badgeTone      = 'safe'
                description    = if ($rbCount -gt 0) { "$rbCount deleted item(s) waiting in the Recycle Bin. Emptying frees space permanently." } else { 'Recycle Bin is currently empty.' }
                canClean       = ($rbCount -gt 0)
                defaultChecked = $false
                removeRoot     = $false
                packageName    = $null
            }
            _Step -st $st -msg 'Level 1: Scanning npm cache'

            # Simple safe caches
            $winDir = if ($env:WINDIR) { $env:WINDIR } else { "${osRoot}Windows" }
            $l1Caches = @(
                @{ id='npm-cache'; name='npm cache'; path=(Join-Path $LocalApp 'npm-cache'); desc='Downloaded npm package cache. npm re-downloads packages automatically when needed (does not affect installed node_modules).'; default=$true; adminOnly=$false }
                @{ id='pip-cache'; name='Python pip cache'; path=(Join-Path $LocalApp 'pip\Cache'); desc='Downloaded Python wheel/source cache. pip recreates this automatically when installing packages.'; default=$true; adminOnly=$false }
                @{ id='gradle-cache'; name='Gradle build cache'; path=(Join-Path $UserHome '.gradle\caches'); desc='Cached Gradle dependencies & build artifacts. Recreated on next Android/Java build (may slow first build slightly).'; default=$false; adminOnly=$false }
                @{ id='win-update-cache'; name='Windows Update Download Cache'; path=(Join-Path $winDir 'SoftwareDistribution\Download'); desc='Downloaded Windows Update installer cache. Click "Restart as Admin" to clear (or use Windows Settings → System → Storage → Temporary files).'; default=$false; adminOnly=$true }
            )
            foreach ($c in $l1Caches) {
                if ($st.CancelRequested) { break }
                $st.Current = "Level 1: Scanning $($c.name)"
                $m = _MeasureDir -root $c.path -st $st
                $needsAdmin = ($c.adminOnly -and -not $IsAdmin)
                $canClean = ($m.exists -and $m.files -gt 0 -and -not $needsAdmin)
                _AddItem -st $st -level 1 -item @{
                    id             = $c.id
                    name           = $c.name
                    path           = $c.path
                    kind           = 'folder-contents'
                    exists         = $m.exists
                    bytes          = [long]$m.bytes
                    totalBytes     = [long]$m.bytes
                    size           = if ($m.exists) { _FmtSize $m.bytes } else { '—' }
                    files          = [long]$m.files
                    badge          = if ($needsAdmin) { 'Admin required' } elseif ($c.default) { 'Safe cache' } else { 'Cache · Review' }
                    badgeTone      = if ($needsAdmin) { 'review' } else { 'safe' }
                    description    = $c.desc
                    canClean       = $canClean
                    defaultChecked = ($canClean -and $c.default -and $m.bytes -gt 0)
                    removeRoot     = $false
                    packageName    = $null
                }
                _Step -st $st -msg "Level 1: Finished $($c.name)"
            }
            $st.Levels['L1'].state = if ($st.CancelRequested) { 'cancelled' } else { 'completed' }
            $st.Levels['L1'].lastScanned = (Get-Date).ToString('HH:mm:ss')
        }

        # ==============================================================
        # LEVEL 2: App Leftovers, Updaters & Browser Caches
        # ==============================================================
        if (($RequestedLevels -contains 2) -and -not $st.CancelRequested) {
            # Adobe WebView2 cache
            $adobeWebPath = Join-Path $LocalApp 'Adobe\Acrobat\AVWebview2\DC\EBWebView\Default\Cache'
            $st.Current = "Level 2: Scanning Adobe WebView2 cache"
            $m = _MeasureDir -root $adobeWebPath -st $st
            _AddItem -st $st -level 2 -item @{
                id             = 'adobe-webview-cache'
                name           = 'Adobe Acrobat WebView2 cache'
                path           = $adobeWebPath
                kind           = 'folder-contents'
                exists         = $m.exists
                bytes          = [long]$m.bytes
                size           = if ($m.exists) { _FmtSize $m.bytes } else { '—' }
                files          = [long]$m.files
                badge          = 'App cache'
                badgeTone      = 'safe'
                recTag         = 'Recommended to remove'
                recTone        = 'good'
                description    = 'Embedded Acrobat browser cache only; not PDFs, settings, or Chrome data. Close Adobe Acrobat first.'
                canClean       = ($m.exists -and $m.files -gt 0)
                defaultChecked = $false
                removeRoot     = $false
                packageName    = $null
            }
            _Step -st $st -msg 'Level 2: Scanning Adobe leftover installers'

            # Adobe Self Extractor GUID payloads & ARM temp .tmp installers
            $adobeRoot = Join-Path $LocalApp 'Adobe'
            if (Test-Path -LiteralPath $adobeRoot -PathType Container) {
                $guidDirs = @(Get-ChildItem -LiteralPath $adobeRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}$' })
                $idx = 0
                foreach ($gd in $guidDirs) {
                    if ($st.CancelRequested) { break }
                    $largeFiles = @(Get-ChildItem -LiteralPath $gd.FullName -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Length -ge 25MB })
                    foreach ($lf in $largeFiles) {
                        $idx++
                        $desc = 'Large cached payload inside an Adobe installer GUID folder (e.g., Adobe Self Extractor). Verify Acrobat is not updating before clearing.'
                        try {
                            $vi = $lf.VersionInfo
                            if ($vi -and ($vi.ProductName -or $vi.FileDescription)) {
                                $desc = "Detected: $($vi.ProductName) $($vi.FileDescription) $($vi.FileVersion). Safe to remove if Adobe is not actively updating."
                            }
                        } catch {}
                        _AddItem -st $st -level 2 -item @{
                            id             = "adobe-payload-$idx"
                            name           = "Adobe installer payload ($($lf.Name.Substring(0, [math]::Min(12, $lf.Name.Length)))...)"
                            path           = $lf.FullName
                            kind           = 'single-file'
                            exists         = $true
                            bytes          = [long]$lf.Length
                            size           = _FmtSize $lf.Length
                            files          = [long]1
                            badge          = 'Review first'
                            badgeTone      = 'review'
                            recTag         = 'Optional · Verify first'
                            recTone        = 'opt'
                            description    = $desc
                            canClean       = $true
                            defaultChecked = $false
                            removeRoot     = $false
                            packageName    = $null
                        }
                    }
                }
                $armDir = Join-Path $adobeRoot 'ARM'
                if (Test-Path -LiteralPath $armDir -PathType Container) {
                    $armTmps = @(Get-ChildItem -LiteralPath $armDir -Recurse -File -Filter '*.tmp' -ErrorAction SilentlyContinue | Where-Object { $_.Length -ge 10MB })
                    $tIdx = 0
                    foreach ($tf in $armTmps) {
                        $tIdx++
                        _AddItem -st $st -level 2 -item @{
                            id             = "adobe-arm-tmp-$tIdx"
                            name           = "Adobe Reader temp file ($($tf.Name))"
                            path           = $tf.FullName
                            kind           = 'single-file'
                            exists         = $true
                            bytes          = [long]$tf.Length
                            size           = _FmtSize $tf.Length
                            files          = [long]1
                            badge          = 'Temp installer'
                            badgeTone      = 'review'
                            recTag         = 'Recommended to remove'
                            recTone        = 'good'
                            description    = 'Leftover Adobe ARM on-demand installer temp file. Close Adobe Reader before clearing.'
                            canClean       = $true
                            defaultChecked = $false
                            removeRoot     = $false
                            packageName    = $null
                        }
                    }
                }
            }
            _Step -st $st -msg 'Level 2: Scanning app *-updater download folders'

            # Dynamic *-updater folders in LocalAppData
            $updaterDirs = @(Get-ChildItem -LiteralPath $LocalApp -Directory -Filter '*-updater' -ErrorAction SilentlyContinue)
            $foundUpdater = $false
            foreach ($ud in $updaterDirs) {
                if ($st.CancelRequested) { break }
                $foundUpdater = $true
                $m = _MeasureDir -root $ud.FullName -st $st
                $slug = ($ud.Name -replace '[^a-zA-Z0-9_-]', '-').ToLowerInvariant()
                _AddItem -st $st -level 2 -item @{
                    id             = "updater-$slug"
                    name           = "Updater downloads ($($ud.Name))"
                    path           = $ud.FullName
                    kind           = 'folder-contents'
                    exists         = $m.exists
                    bytes          = [long]$m.bytes
                    size           = _FmtSize $m.bytes
                    files          = [long]$m.files
                    badge          = 'Old installer'
                    badgeTone      = 'review'
                    recTag         = 'Optional · Verify first'
                    recTone        = 'opt'
                    description    = 'Downloaded app installer/updater cache. Only clear when this app is not actively installing an update.'
                    canClean       = ($m.exists -and $m.files -gt 0)
                    defaultChecked = $false
                    removeRoot     = $true
                    packageName    = $null
                }
            }
            if (-not $foundUpdater) {
                _AddItem -st $st -level 2 -item @{
                    id             = 'app-updater-missing'
                    name           = 'App updater folders (*-updater)'
                    path           = (Join-Path $LocalApp '*-updater')
                    kind           = 'info'
                    exists         = $false
                    bytes          = [long]0
                    size           = '—'
                    files          = 0
                    badge          = 'Clean'
                    badgeTone      = 'safe'
                    description    = 'No *-updater download folders found in AppData\Local.'
                    canClean       = $false
                    defaultChecked = $false
                    removeRoot     = $false
                    packageName    = $null
                }
            }
            _Step -st $st -msg 'Level 2: Scanning browser caches'

            # Browser caches ONLY (never profiles, bookmarks, history, or passwords)
            $browserCaches = @(
                @{ id='chrome-cache'; name='Google Chrome HTTP Cache'; path=(Join-Path $LocalApp 'Google\Chrome\User Data\Default\Cache\Cache_Data'); desc='Temporary web images/scripts cache only. Does NOT touch history, bookmarks, extensions, or saved logins. Close Chrome first.' }
                @{ id='edge-cache'; name='Microsoft Edge HTTP Cache'; path=(Join-Path $LocalApp 'Microsoft\Edge\User Data\Default\Cache\Cache_Data'); desc='Temporary web images/scripts cache only. Does NOT touch history, bookmarks, extensions, or saved logins. Close Edge first.' }
            )
            foreach ($bc in $browserCaches) {
                if ($st.CancelRequested) { break }
                $st.Current = "Level 2: Scanning $($bc.name)"
                $m = _MeasureDir -root $bc.path -st $st
                _AddItem -st $st -level 2 -item @{
                    id             = $bc.id
                    name           = $bc.name
                    path           = $bc.path
                    kind           = 'folder-contents'
                    exists         = $m.exists
                    bytes          = [long]$m.bytes
                    size           = if ($m.exists) { _FmtSize $m.bytes } else { '—' }
                    files          = [long]$m.files
                    badge          = 'Cache only'
                    badgeTone      = 'safe'
                    recTag         = 'Optional · May affect offline PWAs'
                    recTone        = 'opt'
                    description    = $bc.desc
                    canClean       = ($m.exists -and $m.files -gt 0)
                    defaultChecked = $false
                    removeRoot     = $false
                    packageName    = $null
                }
                _Step -st $st -msg "Level 2: Finished $($bc.name)"
            }

            # Firefox cache2
            $ffRoot = Join-Path $LocalApp 'Mozilla\Firefox\Profiles'
            [long]$ffBytes = 0
            [long]$ffFiles = 0
            $ffExists = $false
            $ffFirst = $ffRoot
            if (Test-Path -LiteralPath $ffRoot -PathType Container) {
                $profs = @(Get-ChildItem -LiteralPath $ffRoot -Directory -ErrorAction SilentlyContinue)
                $pIdx = 0
                foreach ($pf in $profs) {
                    $c2 = Join-Path $pf.FullName 'cache2'
                    if (Test-Path -LiteralPath $c2 -PathType Container) {
                        $pIdx++
                        $ffExists = $true
                        $m = _MeasureDir -root $c2 -st $st
                        _AddItem -st $st -level 2 -item @{
                            id             = "firefox-cache-$pIdx"
                            name           = "Firefox Cache ($($pf.Name))"
                            path           = $c2
                            kind           = 'folder-contents'
                            exists         = $true
                            bytes          = [long]$m.bytes
                            size           = _FmtSize $m.bytes
                            files          = [long]$m.files
                            badge          = 'Cache only'
                            badgeTone      = 'safe'
                            recTag         = 'Optional · May affect offline PWAs'
                            recTone        = 'opt'
                            description    = 'Firefox cache2 folder only. Does NOT affect bookmarks, logins, or tabs. Offline PWAs/web apps may re-download assets. Close Firefox first.'
                            canClean       = ($m.files -gt 0)
                            defaultChecked = $false
                            removeRoot     = $false
                            packageName    = $null
                        }
                    }
                }
            }
            if (-not $ffExists) {
                _AddItem -st $st -level 2 -item @{
                    id='firefox-cache'; name='Mozilla Firefox Cache'; path=$ffFirst; kind='info'; exists=$false; bytes=[long]0; size='—'; files=0
                    badge='Not found'; badgeTone='muted'; description='No Firefox cache2 folder detected.'; canClean=$false; defaultChecked=$false; removeRoot=$false; packageName=$null
                }
            }
            _Step -st $st -msg 'Level 2: Complete'
            $st.Levels['L2'].state = if ($st.CancelRequested) { 'cancelled' } else { 'completed' }
            $st.Levels['L2'].lastScanned = (Get-Date).ToString('HH:mm:ss')
        }

        # ==============================================================
        # LEVEL 3: Developer Tools & Runtimes
        # ==============================================================
        if (($RequestedLevels -contains 3) -and -not $st.CancelRequested) {
            $sdkRoot = Join-Path $LocalApp 'Android\Sdk'
            $activeAvds = _GetActiveAvdInfo

            # Android SDK system-images (cross-referenced with AVDs!)
            $st.Current = 'Level 3: Scanning Android SDK system images'
            $sysRoot = Join-Path $sdkRoot 'system-images'
            if (Test-Path -LiteralPath $sysRoot -PathType Container) {
                $apis = @(Get-ChildItem -LiteralPath $sysRoot -Directory -ErrorAction SilentlyContinue)
                foreach ($apiDir in $apis) {
                    if ($st.CancelRequested) { break }
                    $m = _MeasureDir -root $apiDir.FullName -st $st
                    $apiKey = $apiDir.Name.ToLowerInvariant()
                    $usedBy = @()
                    if ($activeAvds.ContainsKey($apiKey)) { $usedBy = @($activeAvds[$apiKey]) }
                    $inUse = ($usedBy.Count -gt 0)
                    $slug = ($apiDir.Name -replace '[^a-zA-Z0-9_-]', '-').ToLowerInvariant()
                    _AddItem -st $st -level 3 -item @{
                        id             = "android-sysimg-$slug"
                        name           = "Android System Image: $($apiDir.Name)"
                        path           = $apiDir.FullName
                        kind           = 'folder-contents'
                        exists         = $true
                        bytes          = [long]$m.bytes
                        size           = _FmtSize $m.bytes
                        files          = [long]$m.files
                        badge          = if ($inUse) { "Protected · Used by $($usedBy -join ', ')" } else { 'Unused by AVDs' }
                        badgeTone      = if ($inUse) { 'safe' } else { 'risk' }
                        recTag         = if ($inUse) { 'Not removable from here' } else { 'Optional · Safe if unused' }
                        recTone        = if ($inUse) { 'no' } else { 'opt' }
                        description    = if ($inUse) { "Actively referenced by emulator AVD ($($usedBy -join ', ')). Protected from deletion here." } else { 'No configured AVD references this Android API image. Safe to delete if you no longer need it; re-download anytime via Android Studio.' }
                        canClean       = (-not $inUse -and $m.files -gt 0)
                        defaultChecked = $false
                        removeRoot     = $true
                        packageName    = $null
                    }
                }
            }
            _Step -st $st -msg 'Level 3: Scanning Android SDK temp folders'

            # Android SDK temp/download intermediates
            foreach ($subName in @('.downloadIntermediates', '.temp')) {
                $sp = Join-Path $sdkRoot $subName
                if (Test-Path -LiteralPath $sp -PathType Container) {
                    $m = _MeasureDir -root $sp -st $st
                    if ($m.bytes -gt 0) {
                        $slug = ($subName -replace '[^a-zA-Z0-9]', '').ToLowerInvariant()
                        _AddItem -st $st -level 3 -item @{
                            id             = "android-$slug"
                            name           = "Android SDK $subName"
                            path           = $sp
                            kind           = 'folder-contents'
                            exists         = $true
                            bytes          = [long]$m.bytes
                            size           = _FmtSize $m.bytes
                            files          = [long]$m.files
                            badge          = 'Temp cache'
                            badgeTone      = 'safe'
                            recTag         = 'Recommended to remove'
                            recTone        = 'good'
                            description    = 'Leftover SDK Manager download/staging files.'
                            canClean       = $true
                            defaultChecked = $false
                            removeRoot     = $false
                            packageName    = $null
                        }
                    }
                }
            }

            # Read-only overview of remaining major Android SDK subfolders
            foreach ($comp in @('emulator', 'platforms', 'build-tools', 'sources', 'cmdline-tools')) {
                $cp = Join-Path $sdkRoot $comp
                if (Test-Path -LiteralPath $cp -PathType Container) {
                    $m = _MeasureDir -root $cp -st $st
                    if ($m.bytes -ge 50MB) {
                        _AddItem -st $st -level 3 -item @{
                            id             = "android-info-$comp"
                            name           = "Android SDK · $comp"
                            path           = $cp
                            kind           = 'info'
                            exists         = $true
                            bytes          = [long]$m.bytes
                            size           = _FmtSize $m.bytes
                            files          = [long]$m.files
                            badge          = 'Read-only'
                            badgeTone      = 'muted'
                            recTag         = 'Not removable from here'
                            recTone        = 'no'
                            description    = 'Core Android SDK folder. Manage versions through Android Studio SDK Manager.'
                            canClean       = $false
                            defaultChecked = $false
                            removeRoot     = $false
                            packageName    = $null
                        }
                    }
                }
            }
            _Step -st $st -msg 'Level 3: Scanning Python installations'

            # Python installations (detect orphaned leftover folders vs active installs)
            $pyRoot = Join-Path $LocalApp 'Programs\Python'
            if (Test-Path -LiteralPath $pyRoot -PathType Container) {
                $pyDirs = @(Get-ChildItem -LiteralPath $pyRoot -Directory -Filter 'Python*' -ErrorAction SilentlyContinue)
                foreach ($pd in $pyDirs) {
                    if ($st.CancelRequested) { break }
                    $m = _MeasureDir -root $pd.FullName -st $st
                    $hasExe = Test-Path -LiteralPath (Join-Path $pd.FullName 'python.exe') -PathType Leaf
                    $ver = ($pd.Name -replace '^Python(\d)(\d+)$', '$1.$2')
                    $slug = $pd.Name.ToLowerInvariant()
                    _AddItem -st $st -level 3 -item @{
                        id             = "python-$slug"
                        name           = if ($hasExe) { "Python $ver (Installed)" } else { "Python $ver (Orphaned leftover)" }
                        path           = $pd.FullName
                        kind           = if ($hasExe) { 'info' } else { 'folder-contents' }
                        exists         = $true
                        bytes          = [long]$m.bytes
                        size           = _FmtSize $m.bytes
                        files          = [long]$m.files
                        badge          = if ($hasExe) { 'Active install' } else { 'Orphaned leftover' }
                        badgeTone      = if ($hasExe) { 'muted' } else { 'risk' }
                        recTag         = if ($hasExe) { 'Not removable from here' } else { 'Recommended to remove' }
                        recTone        = if ($hasExe) { 'no' } else { 'good' }
                        description    = if ($hasExe) { "Installed Python runtime. To remove safely, run non-admin: winget uninstall --id Python.Python.$ver --exact (then re-scan for leftover Lib files)." } else { "python.exe is missing — this looks like leftover site-packages/Lib files remaining after uninstall." }
                        canClean       = (-not $hasExe -and $m.files -gt 0)
                        defaultChecked = $false
                        removeRoot     = $true
                        packageName    = $null
                    }
                }
            }
            _Step -st $st -msg 'Level 3: Checking user ML/tool caches'

            # ~/.cache (HuggingFace, Whisper, Torch, Playwright, etc.)
            $dotCache = Join-Path $UserHome '.cache'
            if (Test-Path -LiteralPath $dotCache -PathType Container) {
                $m = _MeasureDir -root $dotCache -st $st
                if ($m.bytes -ge 10MB) {
                    _AddItem -st $st -level 3 -item @{
                        id             = 'user-dot-cache'
                        name           = 'User .cache (AI / CLI / model caches)'
                        path           = $dotCache
                        kind           = 'folder-contents'
                        exists         = $true
                        bytes          = [long]$m.bytes
                        size           = _FmtSize $m.bytes
                        files          = [long]$m.files
                        badge          = 'Review first'
                        badgeTone      = 'review'
                        recTag         = 'Optional · Verify first'
                        recTone        = 'opt'
                        description    = 'Often contains downloaded HuggingFace/Whisper/Playwright/tool caches. Inspect folder before clearing.'
                        canClean       = $true
                        defaultChecked = $false
                        removeRoot     = $false
                        packageName    = $null
                    }
                }
            }
            _Step -st $st -msg 'Level 3: Complete'
            $st.Levels['L3'].state = if ($st.CancelRequested) { 'cancelled' } else { 'completed' }
            $st.Levels['L3'].lastScanned = (Get-Date).ToString('HH:mm:ss')
        }

        # ==============================================================
        # LEVEL 4: Large Folders, Large Files & App Package Audit
        # ==============================================================
        if (($RequestedLevels -contains 4) -and -not $st.CancelRequested) {
            # 4a. Top AppData\Local folders (>= 50 MB)
            $st.Current = 'Level 4: Auditing top AppData\Local folders'
            $folderRows = New-Object 'System.Collections.Generic.List[object]'
            $topLocal = @(Get-ChildItem -LiteralPath $LocalApp -Directory -ErrorAction SilentlyContinue)
            foreach ($d in $topLocal) {
                if ($st.CancelRequested) { break }
                if (($d.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                $m = _MeasureDir -root $d.FullName -st $st
                if ($m.bytes -ge 50MB) {
                    $fid = "audit-local-" + ($d.Name -replace '[^a-zA-Z0-9_-]', '-').ToLowerInvariant()
                    $st.Targets[$fid] = @{ id=$fid; level=4; name=$d.Name; path=$d.FullName; kind='info'; canClean=$false; packageName=$null; removeRoot=$false }
                    [void]$folderRows.Add(@{
                        id    = $fid
                        name  = $d.Name
                        path  = $d.FullName
                        bytes = [long]$m.bytes
                        size  = _FmtSize $m.bytes
                        files = [long]$m.files
                    })
                }
            }
            $sortedFolders = @($folderRows | Sort-Object { $_.bytes } -Descending | Select-Object -First 12)
            foreach ($sf in $sortedFolders) { [void]$st.Levels['L4'].auditFolders.Add($sf) }
            _Step -st $st -msg 'Level 4: Finding large files (>250 MB) in user folders'

            # 4b. Large files (>= 250 MB) in Downloads, Documents, Desktop, Videos
            $scanRoots = [string[]]@(
                (Join-Path $UserHome 'Downloads'),
                (Join-Path $UserHome 'Documents'),
                (Join-Path $UserHome 'Desktop'),
                (Join-Path $UserHome 'Videos')
            )
            $foundLarge = [LSA.FastScanner]::FindLargeFiles($scanRoots, [long]250MB)
            $fIdx = 0
            $fileRows = New-Object 'System.Collections.Generic.List[object]'
            foreach ($lf in $foundLarge) {
                $fIdx++
                $fid = "audit-file-$fIdx"
                $st.Targets[$fid] = @{ id=$fid; level=4; name=$lf.Name; path=$lf.FullPath; kind='info'; canClean=$false; packageName=$null; removeRoot=$false }
                [void]$fileRows.Add(@{
                    id       = $fid
                    name     = $lf.Name
                    path     = $lf.FullPath
                    bytes    = [long]$lf.Bytes
                    size     = _FmtSize $lf.Bytes
                    modified = $lf.Modified
                })
            }
            $sortedFiles = @($fileRows | Sort-Object { $_.bytes } -Descending | Select-Object -First 15)
            foreach ($sf in $sortedFiles) { [void]$st.Levels['L4'].auditFiles.Add($sf) }
            _Step -st $st -msg 'Level 4: Auditing Microsoft Store / Appx Packages'

            # 4c. Store / Appx Packages data size audit (AppData\Local\Packages)
            $pkgRoot = Join-Path $LocalApp 'Packages'
            $pkgRows = New-Object 'System.Collections.Generic.List[object]'
            if (Test-Path -LiteralPath $pkgRoot -PathType Container) {
                $appxMap = @{}
                try {
                    foreach ($ap in @(Get-AppxPackage -ErrorAction SilentlyContinue)) {
                        $appxMap[$ap.PackageFamilyName] = $ap
                    }
                } catch {}
                $pDirs = @(Get-ChildItem -LiteralPath $pkgRoot -Directory -ErrorAction SilentlyContinue)
                foreach ($pd in $pDirs) {
                    if ($st.CancelRequested) { break }
                    $m = _MeasureDir -root $pd.FullName -st $st
                    if ($m.bytes -ge 25MB) {
                        $ap = if ($appxMap.ContainsKey($pd.Name)) { $appxMap[$pd.Name] } else { $null }
                        $isSys = ($pd.Name -match '^(MicrosoftWindows\.|Microsoft\.Windows|Windows\.|Microsoft\.UI|Microsoft\.VCLibs|Microsoft\.NET|Microsoft\.AAD|Microsoft\.DesktopAppInstaller|Microsoft\.StorePurchaseApp|Microsoft\.WindowsStore)') -or ($ap -and $ap.IsFramework) -or ($ap -and $ap.NonRemovable)
                        $dispName = if ($ap) { $ap.Name } else { ($pd.Name -split '_')[0] }
                        $pidKey = "appx-" + ($pd.Name -replace '[^a-zA-Z0-9_-]', '-').ToLowerInvariant()
                        $canRemove = (-not $isSys -and $null -ne $ap)
                        $st.Targets[$pidKey] = @{
                            id          = $pidKey
                            level       = 4
                            name        = $dispName
                            path        = $pd.FullName
                            kind        = if ($canRemove) { 'appx' } else { 'info' }
                            canClean    = $canRemove
                            packageName = if ($ap) { $ap.PackageFullName } else { $null }
                            removeRoot  = $false
                        }
                        [void]$pkgRows.Add(@{
                            id          = $pidKey
                            name        = $dispName
                            familyName  = $pd.Name
                            path        = $pd.FullName
                            bytes       = [long]$m.bytes
                            size        = _FmtSize $m.bytes
                            isSystem    = $isSys
                            canClean    = $canRemove
                            packageName = if ($ap) { $ap.PackageFullName } else { $null }
                        })
                    }
                }
            }
            $sortedPkgs = @($pkgRows | Sort-Object { $_.bytes } -Descending | Select-Object -First 15)
            foreach ($sp in $sortedPkgs) { [void]$st.Levels['L4'].auditPackages.Add($sp) }
            _Step -st $st -msg 'Level 4: Complete'
            $st.Levels['L4'].state = if ($st.CancelRequested) { 'cancelled' } else { 'completed' }
            $st.Levels['L4'].lastScanned = (Get-Date).ToString('HH:mm:ss')
        }

        $st.State = if ($st.CancelRequested) { 'cancelled' } else { 'completed' }
        $st.Current = if ($st.CancelRequested) { 'Scan stopped by user.' } else { 'Scan completed.' }
        $st.Message = $st.Current
    } catch {
        if ($State) {
            $State.State = 'failed'
            $State.Current = 'Scan error: ' + $_.Exception.Message
            $State.Message = $State.Current
        }
    } finally {
        if ($State) { $State.FinishedAt = Get-Date }
    }
}

try {
    $Root = Split-Path -Parent $MyInvocation.MyCommand.Path
    $ScriptFullPath = $MyInvocation.MyCommand.Path
    $Html = Join-Path $Root 'index.html'
    if (-not (Test-Path -LiteralPath $Html -PathType Leaf)) {
        throw "index.html was not found in: $Root"
    }

    $IsAdmin = Test-IsAdmin

    # Bind to preferred port (for seamless same-tab restart) or pick a free loopback port
    $Listener = $null
    $Port = 0
    $Prefix = $null
    if ($PreferredPort -gt 0 -and $PreferredPort -le 65535) {
        $tryPrefix = "http://127.0.0.1:$PreferredPort/"
        for ($attempt = 0; $attempt -lt 25; $attempt++) {
            try {
                $cand = New-Object System.Net.HttpListener
                $cand.Prefixes.Add($tryPrefix)
                $cand.Start()
                $Listener = $cand
                $Port = $PreferredPort
                $Prefix = $tryPrefix
                break
            } catch {
                if ($cand) { try { $cand.Close() } catch {} }
                Start-Sleep -Milliseconds 200
            }
        }
    }
    if (-not $Listener) {
        $Tcp = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
        $Tcp.Start()
        $Port = ([System.Net.IPEndPoint]$Tcp.LocalEndpoint).Port
        $Tcp.Stop()
        $Prefix = "http://127.0.0.1:$Port/"
        $Listener = New-Object System.Net.HttpListener
        $Listener.Prefixes.Add($Prefix)
        $Listener.Start()
        # If we asked for a specific port but couldn't get it, open a browser tab even if -NoBrowser was passed
        if ($PreferredPort -gt 0) { $NoBrowser = $false }
    }

    # Generate session token
    $RandomBytes = New-Object byte[] 24
    $Rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $Rng.GetBytes($RandomBytes)
    $Token = ([BitConverter]::ToString($RandomBytes)).Replace('-', '').ToLowerInvariant()

    # Synchronized shared state (thread-safe, zero temp files)
    $script:State = [hashtable]::Synchronized(@{
        State             = 'idle'
        CancelRequested   = $false
        Completed         = 0
        Total             = 0
        Current           = 'Ready to scan.'
        Message           = 'Click Scan All Levels or scan any individual card.'
        StartedAt         = $null
        FinishedAt        = $null
        SessionFreedBytes = [long]0
        Targets           = [hashtable]::Synchronized(@{})
        Levels            = [hashtable]::Synchronized(@{
            L1 = [hashtable]::Synchronized(@{ level=1; state='idle'; items=[System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)); reclaimableBytes=[long]0; lastScanned=$null })
            L2 = [hashtable]::Synchronized(@{ level=2; state='idle'; items=[System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)); reclaimableBytes=[long]0; lastScanned=$null })
            L3 = [hashtable]::Synchronized(@{ level=3; state='idle'; items=[System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)); reclaimableBytes=[long]0; lastScanned=$null })
            L4 = [hashtable]::Synchronized(@{ level=4; state='idle'; items=[System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)); reclaimableBytes=[long]0; lastScanned=$null; auditFolders=[System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)); auditFiles=[System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)); auditPackages=[System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)) })
        })
    })
    $script:ActivePS = $null
    $script:ActiveAsync = $null
    $script:ActiveRS = $null
    $script:CleanPS = $null
    $script:CleanAsync = $null
    $script:CleanRS = $null
    $script:CleanState = [hashtable]::Synchronized(@{
        State          = 'idle'
        Level          = 0
        ItemIndex      = 0
        ItemTotal      = 0
        CurrentId      = ''
        Current        = ''
        ActiveIds      = @()
        FilesDeleted   = [long]0
        FilesSkipped   = [long]0
        FilesFailed    = [long]0
        BytesFreed     = [long]0
        BaseDeleted    = [long]0
        BaseSkipped    = [long]0
        BaseFailed     = [long]0
        BaseBytes      = [long]0
        EstimatedBytes = [long]0
        StartedAt      = $null
        FinishedAt     = $null
        Result         = $null
        Error          = $null
    })

    # Async cleanup scriptblock (runs inside a Runspace with live progress)
    $CleanScriptBlock = {
        param(
            [hashtable]$AppState,
            [hashtable]$CleanSt,
            [object[]]$TargetsToClean,
            [string]$TempMode,
            [bool]$IsAdmin,
            [hashtable]$DriveBefore,
            [string]$FnFmtDef,
            [string]$FnDriveDef,
            [string]$FnRmFileDef,
            [string]$FnRmDirDef,
            [string]$FnHistFileDef,
            [string]$FnReadHistDef,
            [string]$FnWriteHistDef,
            [string]$FnAddHistDef,
            [int]$CleanLevel
        )
        # Load shared helpers cleanly inside this Runspace
        Invoke-Expression $FnFmtDef
        Invoke-Expression $FnDriveDef
        Invoke-Expression $FnRmFileDef
        Invoke-Expression $FnRmDirDef
        Invoke-Expression $FnHistFileDef
        Invoke-Expression $FnReadHistDef
        Invoke-Expression $FnWriteHistDef
        Invoke-Expression $FnAddHistDef

        $outcomes = New-Object 'System.Collections.Generic.List[object]'
        [long]$totalFreed = 0
        [long]$cumDel = 0
        [long]$cumSkip = 0
        [long]$cumFail = 0
        $idx = 0

        try {
            foreach ($t in $TargetsToClean) {
                $idx++
                $CleanSt.ItemIndex   = $idx
                $CleanSt.CurrentId   = [string]$t.id
                $CleanSt.Current     = "Preparing to clear $($t.name)…"
                $CleanSt.BaseDeleted = $cumDel
                $CleanSt.BaseSkipped = $cumSkip
                $CleanSt.BaseFailed  = $cumFail
                $CleanSt.BaseBytes   = $totalFreed

                if (-not $t.canClean) {
                    [void]$outcomes.Add(@{ id=$t.id; name=$t.name; level=$t.level; deleted=0; skipped=0; failed=1; bytesFreed=[long]0; sizeFreed='0 B'; note='Target is protected or read-only.' })
                    continue
                }

                if ($t.kind -eq 'temp') {
                    $useAge = ($TempMode -ne 'all')
                    $cutoff = (Get-Date).AddHours(-24)
                    $CleanSt.Current = "Deleting $($t.name)…"
                    $res = Remove-FolderContentsSafe -RootPath $t.path -UseAgeFilter $useAge -Cutoff $cutoff -RemoveRoot $false -Progress $CleanSt -ItemLabel $t.name
                    $totalFreed += [long]$res.bytesFreed; $cumDel += [long]$res.deleted; $cumSkip += [long]$res.skipped; $cumFail += [long]$res.failed
                    $note = if ($res.failed -gt 0) { "$($res.failed) locked/in-use file(s) skipped safely." } else { 'Cleaned successfully.' }
                    [void]$outcomes.Add(@{ id=$t.id; name=$t.name; level=$t.level; deleted=$res.deleted; skipped=$res.skipped; failed=$res.failed; bytesFreed=[long]$res.bytesFreed; sizeFreed=(Format-Size $res.bytesFreed); note=$note })
                }
                elseif ($t.kind -eq 'folder-contents') {
                    $stoppedWu = $false
                    try {
                        if ($t.id -eq 'win-update-cache' -and $IsAdmin) {
                            $CleanSt.Current = "Stopping Windows Update service (wuauserv)…"
                            try {
                                $wu = Get-Service -Name wuauserv -ErrorAction SilentlyContinue
                                if ($wu -and $wu.Status -eq 'Running') { Stop-Service -Name wuauserv -Force -ErrorAction SilentlyContinue; $stoppedWu = $true }
                            } catch {}
                        }
                        $CleanSt.Current = "Deleting $($t.name)…"
                        $res = Remove-FolderContentsSafe -RootPath $t.path -UseAgeFilter $false -RemoveRoot ([bool]$t.removeRoot) -Progress $CleanSt -ItemLabel $t.name
                        $totalFreed += [long]$res.bytesFreed; $cumDel += [long]$res.deleted; $cumSkip += [long]$res.skipped; $cumFail += [long]$res.failed
                        $note = if ($res.failed -gt 0) { "$($res.failed) locked/in-use file(s) skipped. Close the related app to clear the rest." } else { 'Cleaned successfully.' }
                        [void]$outcomes.Add(@{ id=$t.id; name=$t.name; level=$t.level; deleted=$res.deleted; skipped=$res.skipped; failed=$res.failed; bytesFreed=[long]$res.bytesFreed; sizeFreed=(Format-Size $res.bytesFreed); note=$note })
                    } finally {
                        if ($stoppedWu) {
                            $CleanSt.Current = "Restarting Windows Update service (wuauserv)…"
                            try { Start-Service -Name wuauserv -ErrorAction SilentlyContinue } catch {}
                        }
                    }
                }
                elseif ($t.kind -eq 'single-file') {
                    $CleanSt.Current = "Deleting $($t.name)…"
                    $res = Remove-FileSafe -FilePath $t.path
                    if ($res.deleted) {
                        $totalFreed += [long]$res.bytes; $cumDel++
                        [void]$outcomes.Add(@{ id=$t.id; name=$t.name; level=$t.level; deleted=1; skipped=0; failed=0; bytesFreed=[long]$res.bytes; sizeFreed=(Format-Size $res.bytes); note='File removed.' })
                    } else {
                        $cumFail++
                        [void]$outcomes.Add(@{ id=$t.id; name=$t.name; level=$t.level; deleted=0; skipped=0; failed=1; bytesFreed=[long]0; sizeFreed='0 B'; note='File could not be removed (locked or missing).' })
                    }
                }
                elseif ($t.kind -eq 'recycle-bin') {
                    $osLetter = if ($env:SystemDrive) { ($env:SystemDrive.TrimEnd('\') -replace ':$', '') } else { 'C' }
                    $CleanSt.Current = "Emptying Recycle Bin (Drive ${osLetter}:)…"
                    try {
                        [long]$est = 0
                        $sh = New-Object -ComObject Shell.Application
                        $rb = $sh.Namespace(0xA)
                        $cnt = 0
                        if ($rb) {
                            foreach ($it in $rb.Items()) {
                                try { if (-not $it.Path -or $it.Path -like "${osLetter}:\*") { $cnt++; $est += [long]$it.Size } } catch {}
                            }
                        }
                        Clear-RecycleBin -DriveLetter $osLetter -Force -ErrorAction Stop
                        $totalFreed += $est; $cumDel += $cnt
                        [void]$outcomes.Add(@{ id=$t.id; name=$t.name; level=$t.level; deleted=$cnt; skipped=0; failed=0; bytesFreed=$est; sizeFreed=(Format-Size $est); note='Recycle Bin emptied.' })
                    } catch {
                        $cumFail++
                        [void]$outcomes.Add(@{ id=$t.id; name=$t.name; level=$t.level; deleted=0; skipped=0; failed=1; bytesFreed=[long]0; sizeFreed='0 B'; note=$_.Exception.Message })
                    }
                }
                elseif ($t.kind -eq 'appx' -and $t.packageName) {
                    $CleanSt.Current = "Uninstalling $($t.name)…"
                    try {
                        [long]$est = [long]$t.estBytes
                        Remove-AppxPackage -Package $t.packageName -ErrorAction Stop
                        $totalFreed += $est; $cumDel++
                        [void]$outcomes.Add(@{ id=$t.id; name=$t.name; level=$t.level; deleted=1; skipped=0; failed=0; bytesFreed=$est; sizeFreed=(Format-Size $est); note='App package uninstalled.' })
                    } catch {
                        $cumFail++
                        [void]$outcomes.Add(@{ id=$t.id; name=$t.name; level=$t.level; deleted=0; skipped=0; failed=1; bytesFreed=[long]0; sizeFreed='0 B'; note=$_.Exception.Message })
                    }
                }

                $CleanSt.FilesDeleted = $cumDel
                $CleanSt.FilesSkipped = $cumSkip
                $CleanSt.FilesFailed  = $cumFail
                $CleanSt.BytesFreed   = $totalFreed
            }

            $driveAfter = Get-DriveStats
            [long]$realDelta = [math]::Max([long]0, [long]$driveAfter.freeBytes - [long]$DriveBefore.freeBytes)
            $sessionAdd = if ($realDelta -gt $totalFreed) { $realDelta } else { $totalFreed }
            $AppState.SessionFreedBytes = [long]$AppState.SessionFreedBytes + $sessionAdd

            $CleanSt.Result = @{
                outcomes          = @($outcomes.ToArray())
                totalFreedBytes   = [long]$totalFreed
                totalFreedSize    = (Format-Size $totalFreed)
                realDriveDelta    = [long]$realDelta
                realDriveDeltaFmt = (Format-Size $realDelta)
                sessionFreedBytes = [long]$AppState.SessionFreedBytes
                drive             = $driveAfter
            }
            # Persist cleanup record to per-user history.json
            try {
                $histItems = @($outcomes.ToArray() | Where-Object { $_.bytesFreed -gt 0 -or $_.deleted -gt 0 } | ForEach-Object {
                    @{ name = $_.name; bytes = [long]$_.bytesFreed; deleted = [long]$_.deleted; skipped = [long]$_.skipped; failed = [long]$_.failed }
                })
                if ($histItems.Count -gt 0) {
                    Add-HistoryEntry -Level $CleanLevel -FreedBytes ([long]$totalFreed) -DriveDeltaBytes ([long]$realDelta) -Items $histItems
                }
            } catch {}
            $CleanSt.Current = "Cleared $(Format-Size $totalFreed)"
            $CleanSt.State = 'completed'
        } catch {
            $CleanSt.Error = $_.Exception.Message
            $CleanSt.Current = "Cleanup error: $($_.Exception.Message)"
            $CleanSt.State = 'failed'
        } finally {
            $CleanSt.CurrentId = ''
            $CleanSt.FinishedAt = Get-Date
        }
    }

    function Cleanup-FinishedClean {
        if ($script:CleanAsync -and $script:CleanAsync.IsCompleted) {
            $errMsg = $null
            try { $script:CleanPS.EndInvoke($script:CleanAsync) | Out-Null } catch { $errMsg = $_.Exception.Message }
            if (-not $errMsg -and $script:CleanPS.Streams.Error.Count -gt 0) {
                $errMsg = ($script:CleanPS.Streams.Error | Select-Object -First 1).ToString()
            }
            try { $script:CleanPS.Dispose() } catch {}
            try { $script:CleanRS.Close(); $script:CleanRS.Dispose() } catch {}
            $script:CleanPS = $null
            $script:CleanAsync = $null
            $script:CleanRS = $null
            if ($script:CleanState.State -eq 'running') {
                $script:CleanState.State = 'failed'
                $script:CleanState.Error = if ($errMsg) { $errMsg } else { 'Cleanup stopped unexpectedly.' }
                $script:CleanState.Current = "Cleanup error: $($script:CleanState.Error)"
                $script:CleanState.FinishedAt = Get-Date
            }
        }
    }

    function Build-CleanSnapshot {
        Cleanup-FinishedClean
        $elapsedMs = 0
        if ($script:CleanState.StartedAt) {
            $end = if ($script:CleanState.State -eq 'running') { Get-Date } elseif ($script:CleanState.FinishedAt) { $script:CleanState.FinishedAt } else { Get-Date }
            $elapsedMs = [int][math]::Max(0, ($end - $script:CleanState.StartedAt).TotalMilliseconds)
        }
        return @{
            state             = $script:CleanState.State
            level             = [int]$script:CleanState.Level
            itemIndex         = [int]$script:CleanState.ItemIndex
            itemTotal         = [int]$script:CleanState.ItemTotal
            currentId         = [string]$script:CleanState.CurrentId
            current           = [string]$script:CleanState.Current
            activeIds         = @($script:CleanState.ActiveIds)
            filesDeleted      = [long]$script:CleanState.FilesDeleted
            filesSkipped      = [long]$script:CleanState.FilesSkipped
            filesFailed       = [long]$script:CleanState.FilesFailed
            bytesFreed        = [long]$script:CleanState.BytesFreed
            bytesFreedFmt     = (Format-Size ([long]$script:CleanState.BytesFreed))
            estimatedBytes    = [long]$script:CleanState.EstimatedBytes
            elapsedMs         = $elapsedMs
            result            = $script:CleanState.Result
            error             = $script:CleanState.Error
            sessionFreedBytes = [long]$script:State.SessionFreedBytes
            drive             = (Get-DriveStats)
        }
    }

    # Capture function text once so the cleanup Runspace can dot-load identical helpers
    $script:FnFmtDef       = 'function Format-Size { ' + (Get-Command Format-Size).ScriptBlock.ToString() + ' }'
    $script:FnDriveDef     = 'function Get-DriveStats { ' + (Get-Command Get-DriveStats).ScriptBlock.ToString() + ' }'
    $script:FnRmFileDef    = 'function Remove-FileSafe { ' + (Get-Command Remove-FileSafe).ScriptBlock.ToString() + ' }'
    $script:FnRmDirDef     = 'function Remove-FolderContentsSafe { ' + (Get-Command Remove-FolderContentsSafe).ScriptBlock.ToString() + ' }'
    $script:FnHistFileDef  = 'function Get-HistoryFile { ' + (Get-Command Get-HistoryFile).ScriptBlock.ToString() + ' }'
    $script:FnReadHistDef  = 'function Read-HistoryEntries { ' + (Get-Command Read-HistoryEntries).ScriptBlock.ToString() + ' }'
    $script:FnWriteHistDef = 'function Write-HistoryEntries { ' + (Get-Command Write-HistoryEntries).ScriptBlock.ToString() + ' }'
    $script:FnAddHistDef   = 'function Add-HistoryEntry { ' + (Get-Command Add-HistoryEntry).ScriptBlock.ToString() + ' }'

    function Stop-ActiveScan {
        $script:State.CancelRequested = $true
        [LSA.FastScanner]::Cancel = $true
        if ($script:ActivePS) {
            try { $script:ActivePS.BeginStop($null, $null) | Out-Null } catch {}
        }
    }

    function Cleanup-FinishedScan {
        if ($script:ActiveAsync -and $script:ActiveAsync.IsCompleted) {
            $errMsg = $null
            try { $script:ActivePS.EndInvoke($script:ActiveAsync) | Out-Null } catch { $errMsg = $_.Exception.Message }
            if (-not $errMsg -and $script:ActivePS.Streams.Error.Count -gt 0) {
                $errMsg = ($script:ActivePS.Streams.Error | Select-Object -First 1).ToString()
            }
            try { $script:ActivePS.Dispose() } catch {}
            try { $script:ActiveRS.Close(); $script:ActiveRS.Dispose() } catch {}
            $script:ActivePS = $null
            $script:ActiveAsync = $null
            $script:ActiveRS = $null
            if ($script:State.State -eq 'running') {
                if ($script:State.CancelRequested) {
                    $script:State.State = 'cancelled'
                    $script:State.Current = 'Scan stopped by user.'
                } else {
                    $script:State.State = 'failed'
                    $script:State.Current = if ($errMsg) { "Scan error: $errMsg" } else { 'Scan stopped.' }
                }
                $script:State.Message = $script:State.Current
                $script:State.FinishedAt = Get-Date
            }
            # Ensure no level chip remains stuck in 'scanning' state after cancel/error
            foreach ($lk in @('L1','L2','L3','L4')) {
                if ($script:State.Levels[$lk].state -eq 'scanning') {
                    $script:State.Levels[$lk].state = if ($script:State.State -eq 'cancelled') { 'cancelled' } else { 'failed' }
                }
            }
        }
    }

    function Build-StatusSnapshot {
        Cleanup-FinishedScan
        $elapsedMs = 0
        if ($script:State.StartedAt) {
            $end = if ($script:State.State -eq 'running') { Get-Date } elseif ($script:State.FinishedAt) { $script:State.FinishedAt } else { Get-Date }
            $elapsedMs = [int][math]::Max(0, ($end - $script:State.StartedAt).TotalMilliseconds)
        }
        $levelsOut = @{}
        foreach ($k in @('L1','L2','L3','L4')) {
            $lv = $script:State.Levels[$k]
            $itemsArr = @()
            try { $itemsArr = @($lv.items.ToArray()) } catch {}
            $obj = @{
                level            = $lv.level
                state            = $lv.state
                items            = $itemsArr
                reclaimableBytes = [long]$lv.reclaimableBytes
                lastScanned      = $lv.lastScanned
            }
            if ($k -eq 'L4') {
                $af = @(); $afl = @(); $ap = @()
                try { $af = @($lv.auditFolders.ToArray()) } catch {}
                try { $afl = @($lv.auditFiles.ToArray()) } catch {}
                try { $ap = @($lv.auditPackages.ToArray()) } catch {}
                $obj.auditFolders  = $af
                $obj.auditFiles    = $afl
                $obj.auditPackages = $ap
            }
            $levelsOut[$k] = $obj
        }
        $currentText = [string]$script:State.Current
        if ($script:State.State -eq 'running') {
            $lf = [System.Threading.Interlocked]::Read([ref][LSA.FastScanner]::LiveFiles)
            $lb = [System.Threading.Interlocked]::Read([ref][LSA.FastScanner]::LiveBytes)
            if ($lf -gt 255) {
                $currentText = "$currentText  —  $('{0:N0}' -f $lf) files ($(Format-Size $lb))"
            }
        }
        return @{
            state             = $script:State.State
            completed         = [int]$script:State.Completed
            total             = [int]$script:State.Total
            current           = $currentText
            message           = [string]$script:State.Message
            elapsedMs         = $elapsedMs
            sessionFreedBytes = [long]$script:State.SessionFreedBytes
            drive             = (Get-DriveStats)
            levels            = $levelsOut
        }
    }

    Write-Host ''
    Write-Host "Local Storage Assistant $AppVersion" -ForegroundColor Cyan
    Write-Host "Running at: $Prefix" -ForegroundColor Green
    Write-Host "Elevation:  $(if ($IsAdmin) { 'Administrator' } else { 'Standard user' })" -ForegroundColor Gray
    Write-Host 'Keep this window open while using the dashboard. Close it to stop.'
    Write-Host ''
    if (-not $NoBrowser) { Start-Process $Prefix }

    while ($Listener.IsListening) {
        try {
            $Context = $Listener.GetContext()
        } catch [System.Net.HttpListenerException] {
            break
        }
        $Request = $Context.Request
        $Response = $Context.Response
        $Path = $Request.Url.AbsolutePath

        # Loopback-only guard
        if ($Request.RemoteEndPoint.Address.ToString() -notin @('127.0.0.1', '::1')) {
            Send-Response -Response $Response -StatusCode 403 -ContentType 'text/plain' -Bytes ([Text.Encoding]::UTF8.GetBytes('Forbidden'))
            continue
        }

        if ($Path -eq '/' -and $Request.HttpMethod -eq 'GET') {
            $Bytes = [IO.File]::ReadAllBytes($Html)
            Send-Response -Response $Response -StatusCode 200 -ContentType 'text/html; charset=utf-8' -Bytes $Bytes
            continue
        }

        if ($Path -eq '/favicon.ico' -and $Request.HttpMethod -eq 'GET') {
            Send-Response -Response $Response -StatusCode 204 -ContentType 'image/x-icon' -Bytes ([byte[]]@())
            continue
        }

        if ($Path -eq '/api/session' -and $Request.HttpMethod -eq 'GET') {
            Send-Json -Response $Response -StatusCode 200 -Object @{
                token             = $Token
                version           = $AppVersion
                isAdmin           = $IsAdmin
                drive             = (Get-DriveStats)
                sessionFreedBytes = [long]$script:State.SessionFreedBytes
            }
            continue
        }

        # Token guard for all other API routes
        if ($Request.Headers['X-Local-Token'] -cne $Token) {
            Send-Json -Response $Response -StatusCode 403 -Object @{ error = 'Invalid or missing session token.' }
            continue
        }

        if ($Path -eq '/api/drive' -and $Request.HttpMethod -eq 'GET') {
            Send-Json -Response $Response -StatusCode 200 -Object @{
                drive             = (Get-DriveStats)
                sessionFreedBytes = [long]$script:State.SessionFreedBytes
            }
            continue
        }

        if ($Path -eq '/api/scan-start' -and $Request.HttpMethod -eq 'POST') {
            Cleanup-FinishedScan
            Cleanup-FinishedClean
            if ($script:State.State -eq 'running') {
                Send-Json -Response $Response -StatusCode 409 -Object @{ error = 'A scan is already running.' }
                continue
            }
            if ($script:CleanState.State -eq 'running') {
                Send-Json -Response $Response -StatusCode 409 -Object @{ error = 'Wait for the active cleanup to finish before scanning.' }
                continue
            }
            $Data = Read-JsonBody -Request $Request
            [int[]]$reqLevels = @(1, 2, 3, 4)
            if ($Data -and $null -ne $Data.levels) {
                $parsed = @()
                foreach ($x in @($Data.levels)) {
                    $iv = 0
                    if ([int]::TryParse([string]$x, [ref]$iv) -and $iv -ge 1 -and $iv -le 4) { $parsed += $iv }
                }
                if ($parsed.Count -gt 0) { $reqLevels = [int[]]$parsed }
            }
            $tempMode = if ($Data -and $Data.tempMode -eq 'all') { 'all' } else { 'older24h' }

            $script:State.State = 'running'
            $script:State.CancelRequested = $false
            [LSA.FastScanner]::Cancel = $false
            [LSA.FastScanner]::ResetLive()
            $script:State.Completed = 0
            $script:State.Total = 1
            $script:State.Current = 'Preparing scan...'
            $script:State.Message = 'Scan started.'
            $script:State.StartedAt = Get-Date
            $script:State.FinishedAt = $null

            $rs = [runspacefactory]::CreateRunspace()
            $rs.ApartmentState = 'STA'
            $rs.ThreadOptions = 'ReuseThread'
            $rs.Open()
            $ps = [powershell]::Create()
            $ps.Runspace = $rs
            [void]$ps.AddScript($ScanScriptBlock).AddArgument($script:State).AddArgument($reqLevels).AddArgument($tempMode).AddArgument($IsAdmin)
            $script:ActiveRS = $rs
            $script:ActivePS = $ps
            $script:ActiveAsync = $ps.BeginInvoke()

            Send-Json -Response $Response -StatusCode 200 -Object @{ started = $true; levels = $reqLevels }
            continue
        }

        if ($Path -eq '/api/scan-status' -and $Request.HttpMethod -eq 'GET') {
            Send-Json -Response $Response -StatusCode 200 -Object (Build-StatusSnapshot)
            continue
        }

        if ($Path -eq '/api/scan-stop' -and $Request.HttpMethod -eq 'POST') {
            Stop-ActiveScan
            Send-Json -Response $Response -StatusCode 200 -Object @{ stopped = $true }
            continue
        }

        if ($Path -eq '/api/clean-start' -and $Request.HttpMethod -eq 'POST') {
            Cleanup-FinishedScan
            Cleanup-FinishedClean
            if ($script:State.State -eq 'running') {
                Send-Json -Response $Response -StatusCode 409 -Object @{ error = 'Wait for the active scan to finish before clearing.' }
                continue
            }
            if ($script:CleanState.State -eq 'running') {
                Send-Json -Response $Response -StatusCode 409 -Object @{ error = 'Deletion is already in progress.' }
                continue
            }
            $Data = Read-JsonBody -Request $Request
            $tempMode = if ($Data -and $Data.tempMode -eq 'all') { 'all' } else { 'older24h' }
            $reqLevel = if ($Data -and $Data.level) { [int]$Data.level } else { 0 }
            $ids = @()
            if ($Data -and $null -ne $Data.ids) {
                $ids = @($Data.ids | ForEach-Object { [string]$_ } | Where-Object { $_ -ne '' })
            }
            if ($ids.Count -eq 0) {
                Send-Json -Response $Response -StatusCode 400 -Object @{ error = 'No targets selected.' }
                continue
            }

            $targetsToClean = New-Object 'System.Collections.Generic.List[object]'
            [long]$estBytes = 0
            $validIds = @()
            foreach ($id in $ids) {
                if (-not $script:State.Targets.ContainsKey($id)) { continue }
                $t = $script:State.Targets[$id]
                # Estimate bytes from current level items / audit packages
                [long]$itemBytes = 0
                $lvKey = "L$($t.level)"
                if ($script:State.Levels.ContainsKey($lvKey)) {
                    $foundIt = @($script:State.Levels[$lvKey].items.ToArray() | Where-Object { $_.id -eq $id } | Select-Object -First 1)
                    if ($foundIt) { $itemBytes = [long]$foundIt.bytes }
                    elseif ($lvKey -eq 'L4' -and $script:State.Levels[$lvKey].auditPackages) {
                        $foundPkg = @($script:State.Levels[$lvKey].auditPackages.ToArray() | Where-Object { $_.id -eq $id } | Select-Object -First 1)
                        if ($foundPkg) { $itemBytes = [long]$foundPkg.bytes }
                    }
                }
                $estBytes += $itemBytes
                $validIds += $id
                [void]$targetsToClean.Add(@{
                    id          = $t.id
                    level       = $t.level
                    name        = $t.name
                    path        = $t.path
                    kind        = $t.kind
                    canClean    = [bool]$t.canClean
                    packageName = $t.packageName
                    removeRoot  = [bool]$t.removeRoot
                    estBytes    = $itemBytes
                })
            }
            if ($targetsToClean.Count -eq 0) {
                Send-Json -Response $Response -StatusCode 400 -Object @{ error = 'No valid targets found. Please re-scan first.' }
                continue
            }

            $script:CleanState.State          = 'running'
            $script:CleanState.Level          = $reqLevel
            $script:CleanState.ItemIndex      = 0
            $script:CleanState.ItemTotal      = $targetsToClean.Count
            $script:CleanState.CurrentId      = ''
            $script:CleanState.Current        = 'Starting deletion…'
            $script:CleanState.ActiveIds      = @($validIds)
            $script:CleanState.FilesDeleted   = [long]0
            $script:CleanState.FilesSkipped   = [long]0
            $script:CleanState.FilesFailed    = [long]0
            $script:CleanState.BytesFreed     = [long]0
            $script:CleanState.BaseDeleted    = [long]0
            $script:CleanState.BaseSkipped    = [long]0
            $script:CleanState.BaseFailed     = [long]0
            $script:CleanState.BaseBytes      = [long]0
            $script:CleanState.EstimatedBytes = $estBytes
            $script:CleanState.StartedAt      = Get-Date
            $script:CleanState.FinishedAt     = $null
            $script:CleanState.Result         = $null
            $script:CleanState.Error          = $null

            $driveBefore = Get-DriveStats
            $crs = [runspacefactory]::CreateRunspace()
            $crs.ApartmentState = 'STA'
            $crs.ThreadOptions = 'ReuseThread'
            $crs.Open()
            $cps = [powershell]::Create()
            $cps.Runspace = $crs
            [void]$cps.AddScript($CleanScriptBlock).
                AddArgument($script:State).
                AddArgument($script:CleanState).
                AddArgument([object[]]$targetsToClean.ToArray()).
                AddArgument($tempMode).
                AddArgument($IsAdmin).
                AddArgument($driveBefore).
                AddArgument($script:FnFmtDef).
                AddArgument($script:FnDriveDef).
                AddArgument($script:FnRmFileDef).
                AddArgument($script:FnRmDirDef).
                AddArgument($script:FnHistFileDef).
                AddArgument($script:FnReadHistDef).
                AddArgument($script:FnWriteHistDef).
                AddArgument($script:FnAddHistDef).
                AddArgument($reqLevel)
            $script:CleanRS = $crs
            $script:CleanPS = $cps
            $script:CleanAsync = $cps.BeginInvoke()

            Send-Json -Response $Response -StatusCode 200 -Object @{ started = $true; itemCount = $targetsToClean.Count; estimatedBytes = $estBytes }
            continue
        }

        if ($Path -eq '/api/clean-status' -and $Request.HttpMethod -eq 'GET') {
            Send-Json -Response $Response -StatusCode 200 -Object (Build-CleanSnapshot)
            continue
        }

        if ($Path -eq '/api/history' -and $Request.HttpMethod -eq 'GET') {
            $entries = @(Read-HistoryEntries)
            [long]$totalBytes = 0
            foreach ($e in $entries) {
                try { $totalBytes += [long]$e.freedBytes } catch {}
            }
            Send-Json -Response $Response -StatusCode 200 -Object @{
                entries    = $entries
                totalBytes = $totalBytes
                totalGB    = [math]::Round($totalBytes / 1GB, 3)
                totalRuns  = $entries.Count
            }
            continue
        }

        if ($Path -eq '/api/history-add' -and $Request.HttpMethod -eq 'POST') {
            $Data = Read-JsonBody -Request $Request
            if (-not $Data) {
                Send-Json -Response $Response -StatusCode 400 -Object @{ error = 'Invalid request body.' }
                continue
            }
            $gb = 0.0
            if (-not [double]::TryParse([string]$Data.gb, [ref]$gb) -or $gb -le 0) {
                Send-Json -Response $Response -StatusCode 400 -Object @{ error = 'Enter a valid GB amount greater than 0.' }
                continue
            }
            [long]$bytes = [long][math]::Round($gb * 1GB)
            $label = if ($Data.label -and [string]$Data.label -ne '') { [string]$Data.label } else { 'Manual cleanup entry' }
            $lv = if ($Data.level -and [int]$Data.level -ge 0 -and [int]$Data.level -le 4) { [int]$Data.level } else { 0 }
            $dateStr = if ($Data.date) { [string]$Data.date } else { '' }
            Add-HistoryEntry -Level $lv -FreedBytes $bytes -DriveDeltaBytes $bytes -Items @(@{ name = $label; bytes = $bytes; deleted = 0; skipped = 0; failed = 0 }) -DateOverride $dateStr
            $entries = @(Read-HistoryEntries)
            [long]$totalBytes = 0
            foreach ($e in $entries) { try { $totalBytes += [long]$e.freedBytes } catch {} }
            Send-Json -Response $Response -StatusCode 200 -Object @{ ok = $true; entries = $entries; totalBytes = $totalBytes; totalGB = [math]::Round($totalBytes / 1GB, 3); totalRuns = $entries.Count }
            continue
        }

        if ($Path -eq '/api/history-clear' -and $Request.HttpMethod -eq 'POST') {
            Write-HistoryEntries -Entries @()
            Send-Json -Response $Response -StatusCode 200 -Object @{ cleared = $true; entries = @(); totalBytes = [long]0; totalGB = 0; totalRuns = 0 }
            continue
        }

        if ($Path -eq '/api/clean' -and $Request.HttpMethod -eq 'POST') {
            Cleanup-FinishedScan
            if ($script:State.State -eq 'running') {
                Send-Json -Response $Response -StatusCode 409 -Object @{ error = 'Wait for the active scan to finish before clearing.' }
                continue
            }
            $Data = Read-JsonBody -Request $Request
            $tempMode = if ($Data -and $Data.tempMode -eq 'all') { 'all' } else { 'older24h' }
            $ids = @()
            if ($Data -and $null -ne $Data.ids) {
                $ids = @($Data.ids | ForEach-Object { [string]$_ } | Where-Object { $_ -ne '' })
            }
            if ($ids.Count -eq 0) {
                Send-Json -Response $Response -StatusCode 400 -Object @{ error = 'No targets selected.' }
                continue
            }

            $driveBefore = Get-DriveStats
            $outcomes = New-Object 'System.Collections.Generic.List[object]'
            [long]$totalFreed = 0

            foreach ($id in $ids) {
                if (-not $script:State.Targets.ContainsKey($id)) {
                    [void]$outcomes.Add(@{ id=$id; name=$id; deleted=0; skipped=0; failed=1; bytesFreed=[long]0; sizeFreed='0 B'; note='Unknown or stale target ID. Re-scan and try again.' })
                    continue
                }
                $t = $script:State.Targets[$id]
                if (-not $t.canClean) {
                    [void]$outcomes.Add(@{ id=$id; name=$t.name; deleted=0; skipped=0; failed=1; bytesFreed=[long]0; sizeFreed='0 B'; note='Target is protected or read-only.' })
                    continue
                }

                if ($t.kind -eq 'temp') {
                    $useAge = ($tempMode -ne 'all')
                    $cutoff = (Get-Date).AddHours(-24)
                    $res = Remove-FolderContentsSafe -RootPath $t.path -UseAgeFilter $useAge -Cutoff $cutoff -RemoveRoot $false
                    $totalFreed += [long]$res.bytesFreed
                    $note = if ($res.failed -gt 0) { "$($res.failed) locked/in-use file(s) skipped safely." } else { 'Cleaned successfully.' }
                    [void]$outcomes.Add(@{ id=$id; name=$t.name; level=$t.level; deleted=$res.deleted; skipped=$res.skipped; failed=$res.failed; bytesFreed=[long]$res.bytesFreed; sizeFreed=(Format-Size $res.bytesFreed); note=$note })
                }
                elseif ($t.kind -eq 'folder-contents') {
                    $stoppedWu = $false
                    if ($t.id -eq 'win-update-cache' -and $IsAdmin) {
                        try {
                            $wu = Get-Service -Name wuauserv -ErrorAction SilentlyContinue
                            if ($wu -and $wu.Status -eq 'Running') { Stop-Service -Name wuauserv -Force -ErrorAction SilentlyContinue; $stoppedWu = $true }
                        } catch {}
                    }
                    $res = Remove-FolderContentsSafe -RootPath $t.path -UseAgeFilter $false -RemoveRoot ([bool]$t.removeRoot)
                    if ($stoppedWu) {
                        try { Start-Service -Name wuauserv -ErrorAction SilentlyContinue } catch {}
                    }
                    $totalFreed += [long]$res.bytesFreed
                    $note = if ($res.failed -gt 0) { "$($res.failed) locked/in-use file(s) skipped. Close the related app to clear the rest." } else { 'Cleaned successfully.' }
                    [void]$outcomes.Add(@{ id=$id; name=$t.name; level=$t.level; deleted=$res.deleted; skipped=$res.skipped; failed=$res.failed; bytesFreed=[long]$res.bytesFreed; sizeFreed=(Format-Size $res.bytesFreed); note=$note })
                }
                elseif ($t.kind -eq 'single-file') {
                    $res = Remove-FileSafe -FilePath $t.path
                    if ($res.deleted) {
                        $totalFreed += [long]$res.bytes
                        [void]$outcomes.Add(@{ id=$id; name=$t.name; level=$t.level; deleted=1; skipped=0; failed=0; bytesFreed=[long]$res.bytes; sizeFreed=(Format-Size $res.bytes); note='File removed.' })
                    } else {
                        [void]$outcomes.Add(@{ id=$id; name=$t.name; level=$t.level; deleted=0; skipped=0; failed=1; bytesFreed=[long]0; sizeFreed='0 B'; note='File could not be removed (locked or missing).' })
                    }
                }
                elseif ($t.kind -eq 'recycle-bin') {
                    try {
                        $osLetter = if ($env:SystemDrive) { ($env:SystemDrive.TrimEnd('\') -replace ':$', '') } else { 'C' }
                        # Measure before emptying
                        [long]$est = 0
                        $sh = New-Object -ComObject Shell.Application
                        $rb = $sh.Namespace(0xA)
                        $cnt = 0
                        if ($rb) {
                            foreach ($it in $rb.Items()) {
                                try {
                                    if (-not $it.Path -or $it.Path -like "${osLetter}:\*") { $cnt++; $est += [long]$it.Size }
                                } catch {}
                            }
                        }
                        Clear-RecycleBin -DriveLetter $osLetter -Force -ErrorAction Stop
                        $totalFreed += $est
                        [void]$outcomes.Add(@{ id=$id; name=$t.name; level=$t.level; deleted=$cnt; skipped=0; failed=0; bytesFreed=$est; sizeFreed=(Format-Size $est); note='Recycle Bin emptied.' })
                    } catch {
                        [void]$outcomes.Add(@{ id=$id; name=$t.name; level=$t.level; deleted=0; skipped=0; failed=1; bytesFreed=[long]0; sizeFreed='0 B'; note=$_.Exception.Message })
                    }
                }
                elseif ($t.kind -eq 'appx' -and $t.packageName) {
                    try {
                        $beforeItem = @($script:State.Levels['L4'].auditPackages.ToArray() | Where-Object { $_.id -eq $id } | Select-Object -First 1)
                        [long]$est = if ($beforeItem) { [long]$beforeItem.bytes } else { [long]0 }
                        Remove-AppxPackage -Package $t.packageName -ErrorAction Stop
                        $totalFreed += $est
                        [void]$outcomes.Add(@{ id=$id; name=$t.name; level=$t.level; deleted=1; skipped=0; failed=0; bytesFreed=$est; sizeFreed=(Format-Size $est); note='App package uninstalled.' })
                    } catch {
                        [void]$outcomes.Add(@{ id=$id; name=$t.name; level=$t.level; deleted=0; skipped=0; failed=1; bytesFreed=[long]0; sizeFreed='0 B'; note=$_.Exception.Message })
                    }
                }
            }

            $driveAfter = Get-DriveStats
            [long]$realDelta = [math]::Max([long]0, [long]$driveAfter.freeBytes - [long]$driveBefore.freeBytes)
            $sessionAdd = if ($realDelta -gt $totalFreed) { $realDelta } else { $totalFreed }
            $script:State.SessionFreedBytes = [long]$script:State.SessionFreedBytes + $sessionAdd

            Send-Json -Response $Response -StatusCode 200 -Object @{
                outcomes          = @($outcomes.ToArray())
                totalFreedBytes   = [long]$totalFreed
                totalFreedSize    = (Format-Size $totalFreed)
                realDriveDelta    = [long]$realDelta
                realDriveDeltaFmt = (Format-Size $realDelta)
                sessionFreedBytes = [long]$script:State.SessionFreedBytes
                drive             = $driveAfter
            }
            continue
        }

        if ($Path -eq '/api/open-path' -and $Request.HttpMethod -eq 'POST') {
            $Data = Read-JsonBody -Request $Request
            $id = if ($Data -and $Data.id) { [string]$Data.id } else { '' }
            if (-not $script:State.Targets.ContainsKey($id)) {
                Send-Json -Response $Response -StatusCode 404 -Object @{ error = 'Path ID not found.' }
                continue
            }
            $p = $script:State.Targets[$id].path
            if (Test-Path -LiteralPath $p -PathType Leaf) {
                Start-Process explorer.exe -ArgumentList ('/select,"' + $p + '"')
                Send-Json -Response $Response -StatusCode 200 -Object @{ opened = $true }
            } elseif (Test-Path -LiteralPath $p -PathType Container) {
                Start-Process explorer.exe -ArgumentList ('"' + $p + '"')
                Send-Json -Response $Response -StatusCode 200 -Object @{ opened = $true }
            } else {
                Send-Json -Response $Response -StatusCode 404 -Object @{ error = 'Location does not exist anymore.' }
            }
            continue
        }

        if ($Path -eq '/api/open-apps-settings' -and $Request.HttpMethod -eq 'POST') {
            try {
                Start-Process 'ms-settings:appsfeatures'
                Send-Json -Response $Response -StatusCode 200 -Object @{ opened = $true }
            } catch {
                Send-Json -Response $Response -StatusCode 500 -Object @{ error = $_.Exception.Message }
            }
            continue
        }

        if ($Path -eq '/api/restart' -and $Request.HttpMethod -eq 'POST') {
            Cleanup-FinishedScan
            Cleanup-FinishedClean
            if ($script:CleanState.State -eq 'running') {
                Send-Json -Response $Response -StatusCode 409 -Object @{ error = 'Wait for the active deletion to finish before restarting.' }
                continue
            }
            try {
                $reArgs = "-NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ScriptFullPath`" -PreferredPort $Port -NoBrowser"
                Start-Process -FilePath 'powershell.exe' -ArgumentList $reArgs -WindowStyle Hidden -ErrorAction Stop
                Send-Json -Response $Response -StatusCode 200 -Object @{ started = $true; isAdmin = $IsAdmin; samePort = $true; port = $Port }
                Stop-ActiveScan
                break
            } catch {
                Send-Json -Response $Response -StatusCode 500 -Object @{ started = $false; error = $_.Exception.Message }
            }
            continue
        }

        if ($Path -eq '/api/restart-admin' -and $Request.HttpMethod -eq 'POST') {
            Cleanup-FinishedClean
            if ($script:CleanState.State -eq 'running') {
                Send-Json -Response $Response -StatusCode 409 -Object @{ error = 'Wait for the active deletion to finish before restarting.' }
                continue
            }
            if ($IsAdmin) {
                Send-Json -Response $Response -StatusCode 200 -Object @{ alreadyAdmin = $true; started = $false }
                continue
            }
            try {
                $elevArgs = "-NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ScriptFullPath`" -PreferredPort $Port -NoBrowser"
                Start-Process -FilePath 'powershell.exe' -ArgumentList $elevArgs -Verb RunAs -WindowStyle Hidden -ErrorAction Stop
                Send-Json -Response $Response -StatusCode 200 -Object @{ started = $true; cancelled = $false; samePort = $true; port = $Port }
                Stop-ActiveScan
                break
            } catch {
                $msg = $_.Exception.Message
                $wasCancelled = ($msg -match 'canceled|cancelled|1223') -or ($_.Exception.InnerException -and $_.Exception.InnerException.NativeErrorCode -eq 1223)
                Send-Json -Response $Response -StatusCode 200 -Object @{ started = $false; cancelled = $wasCancelled; error = if ($wasCancelled) { 'UAC prompt was cancelled.' } else { $msg } }
            }
            continue
        }

        if ($Path -eq '/api/restart-standard' -and $Request.HttpMethod -eq 'POST') {
            Cleanup-FinishedClean
            if ($script:CleanState.State -eq 'running') {
                Send-Json -Response $Response -StatusCode 409 -Object @{ error = 'Wait for the active deletion to finish before restarting.' }
                continue
            }
            if (-not $IsAdmin) {
                Send-Json -Response $Response -StatusCode 200 -Object @{ alreadyStandard = $true; started = $false }
                continue
            }
            try {
                $psInner = "powershell.exe -NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ScriptFullPath`" -PreferredPort $Port -NoBrowser"
                $runasArg = "/trustlevel:0x20000 `"$($psInner.Replace('"', '\"'))`""
                Start-Process -FilePath 'runas.exe' -ArgumentList $runasArg -WindowStyle Hidden -ErrorAction Stop
                Send-Json -Response $Response -StatusCode 200 -Object @{ started = $true; samePort = $true; port = $Port }
                Stop-ActiveScan
                break
            } catch {
                Send-Json -Response $Response -StatusCode 500 -Object @{ started = $false; error = $_.Exception.Message }
            }
            continue
        }

        if ($Path -eq '/api/shutdown' -and $Request.HttpMethod -eq 'POST') {
            Send-Json -Response $Response -StatusCode 200 -Object @{ shutdown = $true }
            Stop-ActiveScan
            break
        }

        Send-Json -Response $Response -StatusCode 404 -Object @{ error = 'Not found.' }
    }

    Stop-ActiveScan
    Cleanup-FinishedScan
    Cleanup-FinishedClean
    try { $Listener.Stop(); $Listener.Close() } catch {}
    exit 0
}
catch {
    Write-StartupError ($_ | Out-String)
    exit 1
}
