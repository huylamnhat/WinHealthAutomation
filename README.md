# WinHealthAutomation
# Đề tài 08: Tự động hóa kiểm kê, quản trị từ xa và báo cáo sức khỏe Windows

Dự án xây dựng bộ công cụ PowerShell phục vụ việc kiểm kê tài nguyên, giám sát trạng thái hệ thống, thực hiện tác vụ thay đổi cấu hình an toàn từ xa qua WinRM và xuất báo cáo sức khỏe định kỳ trên nhiều máy Windows.

## Mục tiêu chính
* Thiết lập kết nối quản trị từ xa (WinRM/PowerShell Remoting) an toàn, không sử dụng `TrustedHosts=*` và không hard-code mật khẩu.
* Tự động thu thập thông tin hệ thống và xuất báo cáo định kỳ (CSV, HTML/JSON).
* Thực hiện tác vụ thay đổi cấu hình đa máy có cơ chế xác nhận, ghi log và kiểm tra hậu điều kiện.
* Xử lý lỗi cô lập từng máy (mất kết nối, thiếu quyền, dịch vụ dừng) và đảm bảo khả năng tái lập.

## Mô hình hệ thống
* **01 máy quản trị** (Controller)
* **03 máy đích** (Windows Server / Windows Client)

## Cấu trúc dự án (Dự kiến)
* `config/` – Cấu hình danh sách máy và tham số hệ thống.
* `src/` – Mã nguồn PowerShell (thu thập dữ liệu, xử lý tác vụ, xuất báo cáo).
* `tests/` – Kịch bản kiểm thử (Pester & Test Matrix).
* `docs/` – Runbook vận hành, hướng dẫn và tài liệu báo cáo.
* `samples/` – Dữ liệu mẫu và báo cáo mẫu.

## Thành viên nhóm
* **[Thành viên 1]:** Hạ tầng Lab, bảo mật WinRM & mô phỏng sự cố.
* **[Thành viên 2]:** Phát triển script PowerShell cốt lõi & xử lý lỗi.
* **[Thành viên 3]:** Xuất báo cáo, kiểm thử (Test Matrix/Pester) & tài liệu bàn giao.
