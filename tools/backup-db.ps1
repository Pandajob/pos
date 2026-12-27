<#
  สำรองฐานข้อมูล POS อัตโนมัติทุกวัน — รันที่ "เครื่องร้าน" (Windows / XAMPP)

      .\backup-db.ps1                               # สำรองเดี๋ยวนี้
      .\backup-db.ps1 -InstallSchedule              # ตั้งให้สำรองทุกวัน 17:00 (ต้องเปิดแบบ admin)
      .\backup-db.ps1 -InstallSchedule -CopyTo E:\pos-backup   # + ก๊อปอีกชุดลง USB
      .\backup-db.ps1 -InstallSchedule -At 20:30
      .\backup-db.ps1 -RemoveSchedule

  ได้ไฟล์ C:\pos-backup\pos_db-<วันเวลา>.zip และบันทึกผลใน C:\pos-backup\backup.log
  ไฟล์ที่ไม่สมบูรณ์จะไม่ถูกเก็บ และของเก่าจะถูกลบเฉพาะตอนที่สำรองรอบใหม่สำเร็จแล้ว

  รหัสออก: 0 = สำเร็จ, 1 = สำรองไม่สำเร็จ, 2 = สำรองได้ แต่ก๊อปไป -CopyTo ไม่ได้

  ในไฟล์มีข้อมูลลูกค้าและ hash รหัสผ่าน ห้ามเอาขึ้น GitHub หรือที่สาธารณะ
#>

#Requires -Version 5.1
[CmdletBinding()]
param(
    [string] $PosRoot   = '',
    [string] $XamppRoot = 'C:\xampp',
    [string] $BackupDir = 'C:\pos-backup',
    [string] $CopyTo    = '',
    [string] $At        = '17:00',
    [int]    $KeepDays  = 30,
    [int]    $Retries   = 5,           # เผื่อ MySQL ยังเปิดไม่เสร็จตอนเพิ่งเปิดเครื่อง
    [int]    $RetryWait = 30,
    [switch] $InstallSchedule,
    [switch] $RemoveSchedule
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

if (-not $PosRoot) { $PosRoot = Split-Path -Parent $PSScriptRoot }
$taskName = 'POS Daily DB Backup'
$minKeep  = 7                          # เหลือไว้อย่างน้อยเท่านี้เสมอ แม้จะเก่าเกิน KeepDays

# ── ตั้ง/ยกเลิกงานอัตโนมัติ ──────────────────────────────────────────────────

if ($InstallSchedule -or $RemoveSchedule) {
    $me = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Host '  ต้องเปิด PowerShell แบบ Run as administrator ก่อน' -ForegroundColor Red
        exit 1
    }
}
if ($RemoveSchedule) {
    try {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        Write-Host '  ยกเลิกการสำรองอัตโนมัติแล้ว (ไฟล์สำรองเดิมยังอยู่)' -ForegroundColor Green
    } catch { Write-Host "  ไม่พบงานชื่อ '$taskName'" -ForegroundColor Yellow }
    exit 0
}
if ($InstallSchedule) {
    $when = [datetime]::ParseExact($At, 'H:mm', [Globalization.CultureInfo]::InvariantCulture)
    $argLine = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$PSCommandPath`"" +
               " -PosRoot `"$($PosRoot.TrimEnd('\'))`" -XamppRoot `"$($XamppRoot.TrimEnd('\'))`"" +
               " -BackupDir `"$($BackupDir.TrimEnd('\'))`" -KeepDays $KeepDays"
    if ($CopyTo) {
        # 'E:\' ลงท้ายด้วย \ ก่อนเครื่องหมาย " จะทำให้ argument เพี้ยน
        if ($CopyTo -match '^[A-Za-z]:\\?$') { $CopyTo = $CopyTo.Substring(0, 2) + '\pos-backup' }
        $argLine += " -CopyTo `"$($CopyTo.TrimEnd('\'))`""
    }
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argLine
    $trig   = New-ScheduledTaskTrigger -Daily -At $when
    # StartWhenAvailable = ถ้าเครื่องปิดอยู่ตอนถึงเวลา จะทำให้ทันทีที่เปิดเครื่องรอบหน้า
    $set    = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries `
                -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
    # SYSTEM = ทำงานได้แม้ไม่มีใคร login และไม่มีหน้าต่างเด้งรบกวนตอนขาย
    $who    = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trig `
        -Settings $set -Principal $who -Force | Out-Null
    Write-Host "  ตั้งสำรองฐานข้อมูลอัตโนมัติทุกวัน $At แล้ว -> $BackupDir" -ForegroundColor Green
    if ($CopyTo) { Write-Host "  และก๊อปอีกชุดไปที่ $CopyTo" -ForegroundColor Green }
    exit 0
}

# ── สำรอง ────────────────────────────────────────────────────────────────────

# ใช้ปฏิทินสากลเสมอ — Windows ภาษาไทยให้ปี พ.ศ. ทำให้ชื่อไฟล์เรียงผิดเมื่อรันคนละ user
$inv       = [Globalization.CultureInfo]::InvariantCulture
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
$logFile   = Join-Path $BackupDir 'backup.log'

function Log ([string]$m, [string]$c = 'Gray') {
    $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss', $inv) + "  $m"
    [System.IO.File]::AppendAllText($logFile, $line + "`r`n", $utf8NoBom)
    Write-Host "  $m" -ForegroundColor $c
}

function Remove-OldBackup ([string]$dir) {
    $limit = (Get-Date).AddDays(-$KeepDays)
    Get-ChildItem -LiteralPath $dir -File |
        Where-Object { $_.Name -match "^$([regex]::Escape($db.database))-\d{8}-\d{6}\.zip$" } |
        Sort-Object Name -Descending | Select-Object -Skip $minKeep |
        Where-Object { $_.LastWriteTime -lt $limit } |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force }
}

$tmp = Join-Path $BackupDir ('.tmp-' + [guid]::NewGuid().ToString('N'))
$code = 1
try {
    $db = @{ hostname = 'localhost'; database = 'pos_db'; username = 'root'; password = ''; port = '3306' }
    $envFile = Join-Path $PosRoot '.env'
    if (Test-Path -LiteralPath $envFile) {
        foreach ($l in ([System.IO.File]::ReadAllText($envFile) -split "`r?`n")) {
            if ($l -match '^\s*database\.default\.(hostname|database|username|password|port)\s*=\s*(.*?)\s*$') {
                $db[$Matches[1]] = $Matches[2] -replace '^([''"])(.*)\1$', '$2'
            }
        }
    }

    $dumpExe = Join-Path $XamppRoot 'mysql\bin\mysqldump.exe'
    if (-not (Test-Path -LiteralPath $dumpExe)) { throw "ไม่พบ $dumpExe" }

    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    $stamp   = (Get-Date).ToString('yyyyMMdd-HHmmss', $inv)
    $name    = "$($db.database)-$stamp"
    $sqlFile = Join-Path $tmp "$name.sql"
    $errFile = Join-Path $tmp 'error.txt'

    $env:MYSQL_PWD = $db.password      # ไม่ใส่ใน command line จะได้ไม่โผล่ใน Task Manager
    $ok = $false
    for ($i = 1; $i -le $Retries; $i++) {
        & $dumpExe "--host=$($db.hostname)" "--port=$($db.port)" "--user=$($db.username)" `
            --single-transaction --default-character-set=utf8mb4 `
            "--log-error=$errFile" "--result-file=$sqlFile" $db.database
        if ($LASTEXITCODE -eq 0) { $ok = $true; break }
        if ($i -lt $Retries) { Start-Sleep -Seconds $RetryWait }
    }
    if (-not $ok) {
        $why = if (Test-Path -LiteralPath $errFile) { (Get-Content -LiteralPath $errFile -Tail 1) } else { '' }
        throw "mysqldump ไม่สำเร็จ: $why"
    }
    # mysqldump เขียนบรรทัดนี้เมื่อ dump ครบเท่านั้น
    if ((Get-Content -LiteralPath $sqlFile -Tail 1) -notlike '-- Dump completed*') {
        throw 'ไฟล์ dump ไม่ครบ (ไม่มีบรรทัด Dump completed)'
    }

    $tmpZip = Join-Path $tmp "$name.zip"
    Compress-Archive -LiteralPath $sqlFile -DestinationPath $tmpZip
    $final = Join-Path $BackupDir "$name.zip"
    Move-Item -LiteralPath $tmpZip -Destination $final
    Log ("OK  $name.zip  ({0:N0} KB)" -f ((Get-Item -LiteralPath $final).Length / 1KB)) 'Green'
    $code = 0
    Remove-OldBackup $BackupDir

    if ($CopyTo) {
        try {
            New-Item -ItemType Directory -Path $CopyTo -Force | Out-Null
            $dst = Join-Path $CopyTo "$name.zip"
            Copy-Item -LiteralPath $final -Destination $dst -Force
            if ((Get-FileHash -LiteralPath $dst).Hash -ne (Get-FileHash -LiteralPath $final).Hash) {
                throw 'ไฟล์ปลายทางไม่ตรงกับต้นฉบับ'
            }
            Log "OK  ก๊อปไปที่ $dst" 'Green'
            Remove-OldBackup $CopyTo
        } catch {
            Log "WARN  ก๊อปไป $CopyTo ไม่ได้: $($_.Exception.Message)" 'Yellow'
            $code = 2
        }
    }
} catch {
    Log "FAIL  $($_.Exception.Message)" 'Red'
    $code = if ($code -eq 0) { 0 } else { 1 }
} finally {
    $env:MYSQL_PWD = $null
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
exit $code
