<#
.SYNOPSIS
    Tác vụ quản trị từ xa an toàn: đảm bảo dịch vụ Windows ở trạng thái Running và Automatic.
.DESCRIPTION
    Thực hiện chuẩn 3 bước trên từng máy:
      1. Precondition: Kiểm tra kết nối WinRM, quyền Admin và đọc trạng thái hiện tại.
      2. Idempotence: Nếu đã Running + Automatic thì ghi Already Compliant và bỏ qua.
      3. Execution & Postcondition: Dùng ShouldProcess (hỗ trợ -WhatIf / -Confirm) để sửa
         rồi đọc lại xác nhận trạng thái Trước -> Sau.
.PARAMETER ServiceName
    Tên dịch vụ cần đảm bảo hoạt động. Mặc định: Spooler (an toàn khi demo).
.PARAMETER ComputersPath
    Đường dẫn file danh sách máy đích.
.PARAMETER ComputerName
    Tùy chọn truyền trực tiếp mảng tên máy.
.PARAMETER CredentialPath
    Đường dẫn file credential XML đã mã hóa DPAPI.
.PARAMETER UseCurrentUser
    Dùng phiên Kerberos của tài khoản Windows đang đăng nhập.
.PARAMETER LogDir
    Thư mục lưu file log và Transcript.
.PARAMETER OperationTimeoutSec
    Thời gian chờ tối đa (giây) cho kết nối WinRM.
.EXAMPLE
    .\src\Invoke-SafeRemediation.ps1 -WhatIf
.EXAMPLE
    .\src\Invoke-SafeRemediation.ps1 -ServiceName Spooler -ComputerName SRV-01.lab.local
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [string]$ServiceName = 'Spooler',
    [string]$ComputersPath = 'C:\WinHealthAutomation\config\computers.txt',
    [string[]]$ComputerName,
    [string]$CredentialPath = 'C:\WinHealthAutomation\config\admin.cred.xml',
    [switch]$UseCurrentUser,
    [string]$LogDir = 'C:\WinHealthAutomation\logs',
    [int]$OperationTimeoutSec = 15
)

# Nạp module dùng chung
$modulePath = Join-Path -Path $PSScriptRoot -ChildPath 'CoreFunctions.psm1'
try {
    Import-Module -Name $modulePath -Force -ErrorAction Stop
}
catch {
    Write-Host "[ERROR] Không thể nạp module '$modulePath': $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}

if (-not (Test-Path -Path $LogDir)) {
    New-Item -Path $LogDir -ItemType Directory -Force -WhatIf:$false -Confirm:$false | Out-Null
}
$runStamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$logPath = Join-Path -Path $LogDir -ChildPath "Remediation_$runStamp.log"
$transcriptPath = Join-Path -Path $LogDir -ChildPath "Transcript_Remediation_$runStamp.txt"
$transcriptStarted = $false

$results = New-Object System.Collections.Generic.List[object]
$exitCode = 0

try {
    try {
        Start-Transcript -Path $transcriptPath -Append -WhatIf:$false -Confirm:$false | Out-Null
        $transcriptStarted = $true
    }
    catch {
        Write-Log -Message "Không thể bật Transcript: $($_.Exception.Message)" -Level WARN -LogPath $logPath
    }

    Write-Log -Message "=== BẮT ĐẦU TÁC VỤ SỬA AN TOÀN (Dịch vụ: $ServiceName | WhatIf: $WhatIfPreference) ===" -Level INFO -LogPath $logPath

    # Đọc danh sách máy
    $targets = @()
    if ($PSBoundParameters.ContainsKey('ComputerName') -and $ComputerName.Count -gt 0) {
        $targets = @($ComputerName | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    }
    else {
        if (-not (Test-Path -Path $ComputersPath)) {
            Write-Log -Message "Lỗi nghiêm trọng: Không tìm thấy file '$ComputersPath'." -Level ERROR -LogPath $logPath
            $exitCode = 2
            throw 'MISSING_INPUT_FILE'
        }
        $targets = @(Get-Content -Path $ComputersPath -Encoding UTF8 |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ -ne '' -and -not $_.StartsWith('#') })
    }

    if ($targets.Count -eq 0) {
        Write-Log -Message "Lỗi nghiêm trọng: Danh sách máy đích đang rỗng." -Level ERROR -LogPath $logPath
        $exitCode = 2
        throw 'EMPTY_COMPUTER_LIST'
    }

    # Đọc credential an toàn
    $credential = $null
    if ($UseCurrentUser) {
        Write-Log -Message "Chế độ -UseCurrentUser: Dùng phiên hiện tại ($env:USERDOMAIN\$env:USERNAME)." -Level INFO -LogPath $logPath
    }
    else {
        try {
            $credential = Import-SafeCredential -Path $CredentialPath
            Write-Log -Message "Đã nạp credential từ '$CredentialPath' ($($credential.UserName))." -Level INFO -LogPath $logPath
        }
        catch {
            Write-Log -Message "Lỗi nghiêm trọng credential: $($_.Exception.Message)" -Level ERROR -LogPath $logPath
            $exitCode = 2
            throw 'CREDENTIAL_ERROR'
        }
    }

    $timeoutMs = $OperationTimeoutSec * 1000
    $sessionOption = New-PSSessionOption -OpenTimeout $timeoutMs -OperationTimeout $timeoutMs -CancelTimeout 5000

    foreach ($comp in $targets) {
        $nowStr = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        $session = $null
        $beforeStatus = 'N/A'
        $beforeStartType = 'N/A'
        $afterStatus = 'N/A'
        $afterStartType = 'N/A'
        $action = 'Failed'
        $checkStatus = 'Error'
        $errorMsg = ''

        try {
            # BƯỚC 1: Precondition - Kết nối WinRM và đọc trạng thái hiện tại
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

            $pre = Invoke-Command -Session $session -ErrorAction Stop -ArgumentList $ServiceName -ScriptBlock {
                param([string]$SvcName)
                $s = Get-Service -Name $SvcName -ErrorAction SilentlyContinue
                if ($null -eq $s) {
                    return [PSCustomObject]@{ Exists = $false; Status = 'NotFound'; StartType = 'N/A' }
                }
                return [PSCustomObject]@{
                    Exists    = $true
                    Status    = $s.Status.ToString()
                    StartType = $s.StartType.ToString()
                }
            }

            if (-not $pre.Exists) {
                $action = 'ServiceNotFound'
                $checkStatus = 'Error'
                $errorMsg = "Không tìm thấy dịch vụ '$ServiceName' trên máy $comp."
                Write-Log -Message "$comp | $errorMsg" -Level ERROR -LogPath $logPath
            }
            else {
                $beforeStatus = $pre.Status
                $beforeStartType = $pre.StartType
                Write-Log -Message "$comp | Precondition: $ServiceName hiện đang $beforeStatus / $beforeStartType" -Level INFO -LogPath $logPath

                # BƯỚC 2: Idempotence - Nếu đã đúng chuẩn thì bỏ qua an toàn
                if ($beforeStatus -eq 'Running' -and $beforeStartType -eq 'Automatic') {
                    $afterStatus = $beforeStatus
                    $afterStartType = $beforeStartType
                    $action = 'AlreadyCompliant'
                    $checkStatus = 'OK'
                    Write-Log -Message "$comp | Already Compliant ($beforeStatus / $beforeStartType) -> bỏ qua." -Level INFO -LogPath $logPath
                }
                else {
                    # BƯỚC 3: Thực thi có xác nhận (-WhatIf / -Confirm) và kiểm tra Postcondition
                    if ($PSCmdlet.ShouldProcess($comp, "Start & Set Automatic service '$ServiceName'")) {
                        $post = Invoke-Command -Session $session -ErrorAction Stop -ArgumentList $ServiceName -ScriptBlock {
                            param([string]$SvcName)
                            Set-Service -Name $SvcName -StartupType Automatic -Confirm:$false -ErrorAction Stop
                            Start-Service -Name $SvcName -Confirm:$false -ErrorAction Stop
                            Start-Sleep -Seconds 1
                            $p = Get-Service -Name $SvcName -ErrorAction Stop
                            [PSCustomObject]@{
                                Status    = $p.Status.ToString()
                                StartType = $p.StartType.ToString()
                            }
                        }

                        $afterStatus = $post.Status
                        $afterStartType = $post.StartType

                        if ($afterStatus -eq 'Running' -and $afterStartType -eq 'Automatic') {
                            $action = 'Remediated'
                            $checkStatus = 'OK'
                            Write-Log -Message "$comp | THÀNH CÔNG: $ServiceName ($beforeStatus/$beforeStartType -> $afterStatus/$afterStartType)" -Level INFO -LogPath $logPath
                        }
                        else {
                            $action = 'PostconditionFailed'
                            $checkStatus = 'Error'
                            $errorMsg = "Postcondition chưa đạt: $afterStatus/$afterStartType"
                            Write-Log -Message "$comp | $errorMsg" -Level ERROR -LogPath $logPath
                        }
                    }
                    else {
                        if ($WhatIfPreference) {
                            $action = 'WhatIfPreview'
                            $checkStatus = 'Skipped'
                            Write-Log -Message "$comp | [WHATIF] Dự kiến chuyển $ServiceName từ $beforeStatus/$beforeStartType -> Running/Automatic (không sửa máy thật)." -Level WARN -LogPath $logPath
                        }
                        else {
                            $action = 'CancelledByUser'
                            $checkStatus = 'Skipped'
                            Write-Log -Message "$comp | Người dùng đã từ chối thay đổi trên $comp." -Level WARN -LogPath $logPath
                        }
                    }
                }
            }
        }
        catch {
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
            $errorMsg = $rawMsg
            Write-Log -Message "$comp -> $($checkStatus): $rawMsg" -Level ERROR -LogPath $logPath
        }
        finally {
            if ($null -ne $session) {
                Remove-PSSession -Session $session -WhatIf:$false -Confirm:$false -ErrorAction SilentlyContinue
            }
        }

        $results.Add([PSCustomObject]@{
            ComputerName    = $comp
            ServiceName     = $ServiceName
            BeforeStatus    = $beforeStatus
            BeforeStartType = $beforeStartType
            AfterStatus     = $afterStatus
            AfterStartType  = $afterStartType
            Action          = $action
            CheckStatus     = $checkStatus
            ErrorMessage    = $errorMsg
            Timestamp       = $nowStr
        })
    }

    $hasFail = @($results | Where-Object { $_.CheckStatus -notin @('OK', 'Skipped') }).Count -gt 0
    $exitCode = if ($hasFail) { 1 } else { 0 }
    Write-Log -Message "=== HOÀN TẤT TÁC VỤ SỬA | ExitCode: $exitCode ===" -Level $(if ($exitCode -eq 0) { 'INFO' } else { 'WARN' }) -LogPath $logPath
}
catch {
    if ($exitCode -ne 2) {
        Write-Log -Message "Lỗi không mong đợi: $($_.Exception.Message)" -Level ERROR -LogPath $logPath
        $exitCode = 1
    }
}
finally {
    if ($transcriptStarted) {
        try { Stop-Transcript -WhatIf:$false -Confirm:$false | Out-Null } catch {}
    }
}

foreach ($item in $results) {
    Write-Output $item
}

exit $exitCode