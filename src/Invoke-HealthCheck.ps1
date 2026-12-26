<#
.SYNOPSIS
    Script kiểm kê và kiểm tra sức khỏe nhiều máy Windows từ xa qua WinRM (Kerberos).
.DESCRIPTION
    Đọc danh sách máy từ computers.txt (hoặc tham số -ComputerName), kết nối từng máy độc lập,
    thu thập thông tin OS, mạng, dung lượng ổ đĩa, dịch vụ, Hotfix, Event Viewer lỗi nghiêm trọng,
    trạng thái Backup; ghi log/Transcript và trả về mảng [PSCustomObject] kèm Exit Code (0/1/2).
.PARAMETER ComputersPath
    Đường dẫn file danh sách máy đích (mỗi dòng 1 FQDN).
.PARAMETER ComputerName
    Tùy chọn truyền trực tiếp danh sách máy (hữu ích khi kiểm thử bằng Pester).
.PARAMETER SettingsPath
    Đường dẫn file settings.json cấu hình dịch vụ cần giám sát và ngưỡng cảnh báo ổ đĩa.
.PARAMETER CredentialPath
    Đường dẫn file credential XML đã mã hóa DPAPI.
.PARAMETER UseCurrentUser
    Dùng thẳng phiên Kerberos của tài khoản Windows đang đăng nhập (phục vụ test thiếu quyền hoặc test cục bộ).
.PARAMETER LogDir
    Thư mục lưu file .log và Transcript.
.PARAMETER OperationTimeoutSec
    Thời gian chờ tối đa (giây) cho mỗi kết nối WinRM để tránh treo khi máy đích tắt.
.EXAMPLE
    powershell.exe -NoProfile -File "C:\WinHealthAutomation\src\Invoke-HealthCheck.ps1"
.EXAMPLE
    .\src\Invoke-HealthCheck.ps1 -UseCurrentUser | .\src\Export-HealthReport.ps1
#>
[CmdletBinding()]
param(
    [string]$ComputersPath = 'C:\WinHealthAutomation\config\computers.txt',
    [string[]]$ComputerName,
    [string]$SettingsPath = 'C:\WinHealthAutomation\config\settings.json',
    [string]$CredentialPath = 'C:\WinHealthAutomation\config\admin.cred.xml',
    [switch]$UseCurrentUser,
    [string]$LogDir = 'C:\WinHealthAutomation\logs',
    [int]$OperationTimeoutSec = 15
)

# 1. Nạp Module dùng chung (CoreFunctions.psm1)
$modulePath = Join-Path -Path $PSScriptRoot -ChildPath 'CoreFunctions.psm1'
try {
    Import-Module -Name $modulePath -Force -ErrorAction Stop
}
catch {
    Write-Host "[ERROR] Không thể nạp module '$modulePath': $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}

# 2. Khởi tạo file log và bật Transcript lưu toàn bộ phiên chạy
if (-not (Test-Path -Path $LogDir)) {
    New-Item -Path $LogDir -ItemType Directory -Force | Out-Null
}
$runStamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$logPath = Join-Path -Path $LogDir -ChildPath "HealthCheck_$runStamp.log"
$transcriptPath = Join-Path -Path $LogDir -ChildPath "Transcript_HealthCheck_$runStamp.txt"
$transcriptStarted = $false

$results = New-Object System.Collections.Generic.List[object]
$exitCode = 0

try {
    try {
        # Dùng Out-Null để thông báo của Start-Transcript không lẫn vào Pipeline xuất báo cáo
        Start-Transcript -Path $transcriptPath -Append | Out-Null
        $transcriptStarted = $true
    }
    catch {
        Write-Log -Message "Không thể bật Transcript: $($_.Exception.Message)" -Level WARN -LogPath $logPath
    }

    Write-Log -Message "=== BẮT ĐẦU KIỂM KÊ & KIỂM TRA SỨC KHỎE HỆ THỐNG ===" -Level INFO -LogPath $logPath

    # 3. Đọc cấu hình từ settings.json (có giá trị mặc định an toàn nếu chưa có file)
    $targetDrive = 'C:'
    $diskWarningPercent = 15
    $servicesToCheck = @('W32Time', 'Spooler', 'WinRM')

    if (Test-Path -Path $SettingsPath) {
        try {
            $cfg = Get-Content -Path $SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($cfg.TargetDrive) { $targetDrive = [string]$cfg.TargetDrive }
            if ($null -ne $cfg.DiskWarningPercent) { $diskWarningPercent = [double]$cfg.DiskWarningPercent }
            if ($cfg.Services -and $cfg.Services.Count -gt 0) {
                $servicesToCheck = @($cfg.Services | ForEach-Object { [string]$_ })
            }
            Write-Log -Message "Đã nạp cấu hình: Ổ=$targetDrive | Ngưỡng cảnh báo=$diskWarningPercent% | Dịch vụ=$($servicesToCheck -join ', ')" -Level INFO -LogPath $logPath
        }
        catch {
            Write-Log -Message "File settings.json lỗi định dạng, dùng cấu hình mặc định: $($_.Exception.Message)" -Level WARN -LogPath $logPath
        }
    }
    else {
        Write-Log -Message "Không thấy '$SettingsPath', sử dụng cấu hình mặc định." -Level WARN -LogPath $logPath
    }

    # 4. Đọc danh sách máy đích (lỗi đầu vào nghiêm trọng -> Exit Code 2)
    $targets = @()
    if ($PSBoundParameters.ContainsKey('ComputerName') -and $ComputerName.Count -gt 0) {
        $targets = @($ComputerName | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    }
    else {
        if (-not (Test-Path -Path $ComputersPath)) {
            Write-Log -Message "Lỗi nghiêm trọng: Không tìm thấy file danh sách máy '$ComputersPath'." -Level ERROR -LogPath $logPath
            $exitCode = 2
            throw 'MISSING_INPUT_FILE'
        }
        $targets = @(Get-Content -Path $ComputersPath -Encoding UTF8 |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ -ne '' -and -not $_.StartsWith('#') })
    }

    if ($targets.Count -eq 0) {
        Write-Log -Message "Lỗi nghiêm trọng: Danh sách máy kiểm tra đang rỗng." -Level ERROR -LogPath $logPath
        $exitCode = 2
        throw 'EMPTY_COMPUTER_LIST'
    }

    # 5. Đọc thông tin xác thực an toàn (không ghi cứng trong code)
    $credential = $null
    if ($UseCurrentUser) {
        Write-Log -Message "Chế độ -UseCurrentUser: Dùng phiên xác thực Kerberos của $env:USERDOMAIN\$env:USERNAME." -Level INFO -LogPath $logPath
    }
    else {
        try {
            $credential = Import-SafeCredential -Path $CredentialPath
            Write-Log -Message "Đã nạp credential an toàn từ '$CredentialPath' (tài khoản: $($credential.UserName))." -Level INFO -LogPath $logPath
        }
        catch {
            Write-Log -Message "Lỗi nghiêm trọng credential: $($_.Exception.Message)" -Level ERROR -LogPath $logPath
            $exitCode = 2
            throw 'CREDENTIAL_ERROR'
        }
    }

    # 6. Vòng lặp kiểm tra từng máy độc lập (1 máy lỗi không làm dừng máy khác)
    $timeoutMs = $OperationTimeoutSec * 1000
    $sessionOption = New-PSSessionOption -OpenTimeout $timeoutMs -OperationTimeout $timeoutMs -CancelTimeout 5000

    foreach ($comp in $targets) {
        Write-Log -Message "Đang kiểm tra máy: $comp ..." -Level INFO -LogPath $logPath
        $nowStr = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        $session = $null

        # Giá trị mặc định khi kết nối thất bại
        $hostname = 'N/A'
        $osName = 'N/A'
        $osBuild = 'N/A'
        $ipAddress = 'N/A'
        $dnsServers = 'N/A'
        $diskTotalGB = 0
        $diskUsedGB = 0
        $diskFreeGB = 0
        $diskFreePercent = 0
        $servicesStatus = 'N/A'
        $hotfixCount = 0
        $latestHotfixDate = 'N/A'
        $top5Hotfixes = 'N/A'
        $criticalErrors7d = 0
        $backupStatus = 'N/A'
        $checkStatus = 'Error'
        $errorMessage = ''

        try {
            # Tạo phiên PowerShell Remoting qua Kerberos (không dùng cấu hình tin cậy rộng)
            $sessionParams = @{
                ComputerName   = $comp
                Authentication = 'Kerberos'
                SessionOption  = $sessionOption
                ErrorAction    = 'Stop'
            }
            if ($null -ne $credential) {
                $sessionParams['Credential'] = $credential
            }

            $session = New-PSSession @sessionParams

            # Thu thập toàn bộ thông tin trên máy đích trong 1 lần gọi Invoke-Command
            $remoteData = Invoke-Command -Session $session -ErrorAction Stop -ArgumentList @($servicesToCheck, $targetDrive) -ScriptBlock {
                param(
                    [string[]]$Services,
                    [string]$DriveId
                )

                # Thông tin hệ điều hành & Build
                $os = Get-CimInstance -ClassName 'Win32_OperatingSystem' -ErrorAction Stop

                # Địa chỉ IPv4 (loại trừ loopback 127.* và APIPA 169.254.*)
                $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                    Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
                    Select-Object -ExpandProperty IPAddress -Unique) -join ', '
                if (-not $ips) { $ips = 'N/A' }

                # Địa chỉ DNS Server IPv4
                $dns = @(Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                    Where-Object { $_.ServerAddresses -and $_.ServerAddresses.Count -gt 0 } |
                    ForEach-Object { $_.ServerAddresses } |
                    Select-Object -Unique) -join ', '
                if (-not $dns) { $dns = 'N/A' }

                # Dung lượng ổ đĩa (mặc định ổ C:)
                $disks = @(Get-CimInstance -ClassName 'Win32_LogicalDisk' -Filter 'DriveType=3' -ErrorAction SilentlyContinue)
                $disk = $disks | Where-Object { $_.DeviceID -eq $DriveId } | Select-Object -First 1
                if ($null -eq $disk -and $disks.Count -gt 0) { $disk = $disks[0] }

                $dTotal = 0; $dUsed = 0; $dFree = 0; $dFreePct = 0; $dName = $DriveId
                if ($null -ne $disk -and $disk.Size -gt 0) {
                    $dName = $disk.DeviceID
                    $dTotal = [math]::Round($disk.Size / 1GB, 2)
                    $dFree = [math]::Round($disk.FreeSpace / 1GB, 2)
                    $dUsed = [math]::Round(($disk.Size - $disk.FreeSpace) / 1GB, 2)
                    $dFreePct = [math]::Round(($disk.FreeSpace / $disk.Size) * 100, 1)
                }

                # Trạng thái các dịch vụ quan trọng
                $svcList = New-Object System.Collections.Generic.List[string]
                $stoppedList = New-Object System.Collections.Generic.List[string]
                foreach ($svcName in $Services) {
                    $svcObj = Get-Service -Name $svcName -ErrorAction SilentlyContinue
                    if ($null -eq $svcObj) {
                        $svcList.Add("${svcName}:NotFound")
                        $stoppedList.Add("${svcName}(NotFound)")
                    }
                    else {
                        $svcList.Add("${svcName}:$($svcObj.Status)")
                        if ($svcObj.Status -ne 'Running') {
                            $stoppedList.Add("${svcName}($($svcObj.Status))")
                        }
                    }
                }

                # Danh sách Hotfix (bọc an toàn trường hợp InstalledOn trống hoặc lỗi định dạng)
                $hotfixes = @(Get-HotFix -ErrorAction SilentlyContinue)
                $hfCount = $hotfixes.Count
                $hfLatest = 'N/A'
                $hfTop5 = 'N/A'
                if ($hfCount -gt 0) {
                    $sortedHf = @($hotfixes | Sort-Object -Property @{ Expression = {
                        try { if ($_.InstalledOn) { [datetime]$_.InstalledOn } else { [datetime]::MinValue } }
                        catch { [datetime]::MinValue }
                    }; Descending = $true })
                    $hfTop5 = (($sortedHf | Select-Object -First 5 | ForEach-Object { $_.HotFixID }) -join ', ')
                    try {
                        if ($sortedHf[0].InstalledOn) {
                            $hfLatest = ([datetime]$sortedHf[0].InstalledOn).ToString('yyyy-MM-dd')
                        }
                    }
                    catch { $hfLatest = 'N/A' }
                }

                # Sự kiện nghiêm trọng (Critical=1, Error=2) trong 7 ngày gần nhất
                $errEvents = @(Get-WinEvent -FilterHashtable @{
                    LogName   = 'System', 'Application'
                    Level     = 1, 2
                    StartTime = (Get-Date).AddDays(-7)
                } -ErrorAction SilentlyContinue)

                # Trạng thái Backup (Server có WSB dùng Get-WBSummary; máy khác kiểm tra wbengine/VSS)
                $bkStatus = 'Unknown'
                $wbCmd = Get-Command -Name 'Get-WBSummary' -ErrorAction SilentlyContinue
                if ($null -ne $wbCmd) {
                    try {
                        $wb = Get-WBSummary -ErrorAction Stop
                        $lastOk = if ($wb.LastSuccessfulBackupTime -and $wb.LastSuccessfulBackupTime.Year -gt 1900) {
                            $wb.LastSuccessfulBackupTime.ToString('yyyy-MM-dd HH:mm')
                        }
                        else {
                            'Chưa có bản backup thành công'
                        }
                        $bkStatus = "WSB | LastSuccess: $lastOk | ResultHR: $($wb.LastBackupResultHR)"
                    }
                    catch {
                        $bkStatus = "WSB installed (không đọc được summary: $($_.Exception.Message))"
                    }
                }
                else {
                    $wbSvc = Get-Service -Name 'wbengine' -ErrorAction SilentlyContinue
                    $vssSvc = Get-Service -Name 'VSS' -ErrorAction SilentlyContinue
                    $wbTxt = if ($wbSvc) { $wbSvc.Status.ToString() } else { 'NotInstalled' }
                    $vssTxt = if ($vssSvc) { $vssSvc.Status.ToString() } else { 'NotFound' }
                    $bkStatus = "No WSB | wbengine:$wbTxt; VSS:$vssTxt"
                }

                # Trả dữ liệu thô dạng đối tượng về máy quản trị
                [PSCustomObject]@{
                    Hostname        = $env:COMPUTERNAME
                    OSName          = $os.Caption
                    OSBuild         = "$($os.Version) (Build $($os.BuildNumber))"
                    IPAddress       = $ips
                    DNSServers      = $dns
                    DiskDrive       = $dName
                    DiskTotalGB     = $dTotal
                    DiskUsedGB      = $dUsed
                    DiskFreeGB      = $dFree
                    DiskFreePercent = $dFreePct
                    ServicesStatus  = ($svcList -join '; ')
                    StoppedServices = @($stoppedList)
                    HotfixCount     = $hfCount
                    LatestHotfixDate= $hfLatest
                    Top5Hotfixes    = $hfTop5
                    CriticalErrors  = $errEvents.Count
                    BackupStatus    = $bkStatus
                }
            }

            # Gán kết quả thu thập vào biến báo cáo
            $hostname = $remoteData.Hostname
            $osName = $remoteData.OSName
            $osBuild = $remoteData.OSBuild
            $ipAddress = $remoteData.IPAddress
            $dnsServers = $remoteData.DNSServers
            $diskTotalGB = $remoteData.DiskTotalGB
            $diskUsedGB = $remoteData.DiskUsedGB
            $diskFreeGB = $remoteData.DiskFreeGB
            $diskFreePercent = $remoteData.DiskFreePercent
            $servicesStatus = $remoteData.ServicesStatus
            $hotfixCount = $remoteData.HotfixCount
            $latestHotfixDate = $remoteData.LatestHotfixDate
            $top5Hotfixes = $remoteData.Top5Hotfixes
            $criticalErrors7d = $remoteData.CriticalErrors
            $backupStatus = $remoteData.BackupStatus

            # Đánh giá trạng thái sức khỏe (OK / Warning)
            $warnings = New-Object System.Collections.Generic.List[string]
            if ($diskTotalGB -gt 0 -and $diskFreePercent -lt $diskWarningPercent) {
                $warnings.Add("Ổ $($remoteData.DiskDrive) trống thấp ($diskFreePercent% < $diskWarningPercent%)")
            }
            if ($remoteData.StoppedServices -and $remoteData.StoppedServices.Count -gt 0) {
                $warnings.Add("Dịch vụ dừng/thiếu: $($remoteData.StoppedServices -join ', ')")
            }

            if ($warnings.Count -gt 0) {
                $checkStatus = 'Warning'
                $errorMessage = ($warnings -join ' | ')
                Write-Log -Message "$comp -> WARNING: $errorMessage" -Level WARN -LogPath $logPath
            }
            else {
                $checkStatus = 'OK'
                Write-Log -Message "$comp -> OK (Đĩa trống $diskFreePercent%, Lỗi 7d: $criticalErrors7d)" -Level INFO -LogPath $logPath
            }
        }
        catch {
            # Phân loại nguyên nhân lỗi cho từng máy nhưng không làm dừng vòng lặp
            $rawMsg = ($_.Exception.Message -replace '\r|\n', ' ').Trim()
            if ($rawMsg -match 'Access is denied|Unauthorized|Logon failure|0x80070005|0x8009030c|0x80090311') {
                $checkStatus = 'AccessDenied'
            }
            elseif ($rawMsg -match 'WinRM|WSMan|cannot find|cannot connect|process the request|network path|timed out|RPC|No such host|resolve') {
                $checkStatus = 'Unreachable'
            }
            else {
                $checkStatus = 'Error'
            }
            $errorMessage = $rawMsg
            Write-Log -Message "$comp -> $($checkStatus): $rawMsg" -Level ERROR -LogPath $logPath
        }
        finally {
            # Luôn đóng phiên PSSession để tránh rò rỉ tài nguyên
            if ($null -ne $session) {
                Remove-PSSession -Session $session -ErrorAction SilentlyContinue
            }
        }

        # Đóng gói đối tượng chuẩn để xuất Pipeline sang script báo cáo của Người 3
        $record = [PSCustomObject]@{
            ComputerName          = $comp
            Hostname              = $hostname
            OSName                = $osName
            OSBuild               = $osBuild
            IPAddress             = $ipAddress
            DNSServers            = $dnsServers
            DiskTotalGB           = $diskTotalGB
            DiskUsedGB            = $diskUsedGB
            DiskFreeGB            = $diskFreeGB
            DiskFreePercent       = $diskFreePercent
            ServicesStatus        = $servicesStatus
            HotfixCount           = $hotfixCount
            LatestHotfixDate      = $latestHotfixDate
            Top5Hotfixes          = $top5Hotfixes
            CriticalErrorEvents7d = $criticalErrors7d
            BackupStatus          = $backupStatus
            CheckStatus           = $checkStatus
            ErrorMessage          = $errorMessage
            Timestamp             = $nowStr
        }
        $results.Add($record)
    }

    # 7. Xác định Exit Code cuối cùng (0: tất cả OK | 1: có Warning/Error/Unreachable/AccessDenied)
    $hasIssue = @($results | Where-Object { $_.CheckStatus -ne 'OK' }).Count -gt 0
    $exitCode = if ($hasIssue) { 1 } else { 0 }

    $okCount = @($results | Where-Object { $_.CheckStatus -eq 'OK' }).Count
    $warnCount = @($results | Where-Object { $_.CheckStatus -eq 'Warning' }).Count
    $errCount = $results.Count - $okCount - $warnCount
    Write-Log -Message "=== HOÀN TẤT | Tổng: $($results.Count) | OK: $okCount | Warning: $warnCount | Lỗi: $errCount | ExitCode: $exitCode ===" -Level $(if ($exitCode -eq 0) { 'INFO' } else { 'WARN' }) -LogPath $logPath
}
catch {
    # Lỗi nghiêm trọng đầu vào (Exit Code 2) đã được log ở trên
    if ($exitCode -ne 2) {
        Write-Log -Message "Lỗi không mong đợi: $($_.Exception.Message)" -Level ERROR -LogPath $logPath
        $exitCode = 1
    }
}
finally {
    if ($transcriptStarted) {
        try { Stop-Transcript | Out-Null } catch {}
    }
}

# Xuất mảng Object sạch ra Pipeline (không trộn dòng log)
foreach ($item in $results) {
    Write-Output $item
}

exit $exitCode