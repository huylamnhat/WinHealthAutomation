function Write-Log {
    <#
    .SYNOPSIS
        Ghi nhật ký hoạt động ra màn hình và file log theo định dạng chuẩn.
    .DESCRIPTION
        Ghi dòng log theo mẫu [yyyy-MM-dd HH:mm:ss] [INFO/WARN/ERROR] Nội dung.
        Sử dụng Write-Host thay cho Write-Output để giữ sạch luồng dữ liệu Pipeline.
    .PARAMETER Message
        Nội dung thông điệp cần ghi.
    .PARAMETER Level
        Mức độ log: INFO, WARN hoặc ERROR. Mặc định là INFO.
    .PARAMETER LogPath
        Đường dẫn đầy đủ đến file .log cần ghi nối tiếp.
    .EXAMPLE
        Write-Log -Message "Bắt đầu kiểm tra" -Level INFO -LogPath "C:\WinHealthAutomation\logs\health.log"
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [Parameter(Mandatory = $false)]
        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO',

        [Parameter(Mandatory = $true)]
        [string]$LogPath
    )

    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$timestamp] [$Level] $Message"

    # Hiển thị màu trực quan trên console, không đẩy chuỗi log vào Pipeline
    $color = switch ($Level) {
        'INFO'  { 'Cyan' }
        'WARN'  { 'Yellow' }
        'ERROR' { 'Red' }
    }
    Write-Host $line -ForegroundColor $color

    # Tự tạo thư mục logs nếu chưa tồn tại (ép -WhatIf:$false để vẫn ghi log khi chạy thử)
    $logFolder = Split-Path -Path $LogPath -Parent
    if ($logFolder -and -not (Test-Path -Path $logFolder)) {
        New-Item -Path $logFolder -ItemType Directory -Force -WhatIf:$false -Confirm:$false | Out-Null
    }

    # Ghi nối tiếp vào file log (ép -WhatIf:$false để Script 2 khi chạy -WhatIf vẫn có file log)
    try {
        Add-Content -Path $LogPath -Value $line -Encoding UTF8 -ErrorAction Stop -WhatIf:$false -Confirm:$false
    }
    catch {
        Write-Host "[$timestamp] [ERROR] Không thể ghi file log '$LogPath': $($_.Exception.Message)" -ForegroundColor Red
    }
}

function Import-SafeCredential {
    <#
    .SYNOPSIS
        Đọc thông tin xác thực đã mã hóa DPAPI từ file XML (Export-Clixml).
    .DESCRIPTION
        Kiểm tra file có tồn tại và đúng kiểu PSCredential trước khi trả về.
        Lưu ý: file Clixml chỉ giải mã được trên đúng máy và tài khoản Windows đã tạo ra nó.
    .PARAMETER Path
        Đường dẫn đến file XML credential.
    .EXAMPLE
        $cred = Import-SafeCredential -Path "C:\WinHealthAutomation\config\admin.cred.xml"
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$Path = 'C:\WinHealthAutomation\config\admin.cred.xml'
    )

    if (-not (Test-Path -Path $Path)) {
        throw "Không tìm thấy file credential tại '$Path'. Hãy tạo bằng Export-Clixml trên ADMIN-01 hoặc dùng cờ -UseCurrentUser để test cục bộ."
    }

    $credObj = Import-Clixml -Path $Path -ErrorAction Stop
    if ($null -eq $credObj -or $credObj -isnot [System.Management.Automation.PSCredential]) {
        throw "File '$Path' không chứa đối tượng PSCredential hợp lệ."
    }

    return $credObj
}

Export-ModuleMember -Function Write-Log, Import-SafeCredential