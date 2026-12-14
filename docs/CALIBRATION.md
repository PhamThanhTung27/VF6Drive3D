# Hướng dẫn lắp đặt & Hiệu chuẩn (Calibration) trên VinFast VF6

Để khoảng cách hiển thị (`5.2m`, `8.4m`, `22m`) khớp với thực tế ngoài đường, bạn chỉ cần làm bước hiệu chuẩn này **1 lần** sau khi chọn vị trí giá đỡ MagSafe.

## 1. Vị trí gắn iPhone 17 Pro Max tối ưu trên VF6
- Gắn giá đỡ **MagSafe xoay ngang** gần cửa gió điều hòa trung tâm (hoặc sát chân kính lái phía trên màn hình trung tâm).
- Đảm bảo cụm camera sau nhìn thẳng ra mặt đường phía trước, **không bị cần gạt nước hay viền taplo che mất nửa dưới ống kính Ultra Wide 120°**.
- Nên dùng giá đỡ MagSafe có **sò lạnh / quạt tản nhiệt** hoặc hướng nhẹ cửa gió điều hòa vào mặt lưng máy khi chạy ban ngày.

## 2. Thông số mặc định cho VF6
| Thông số | Giá trị gợi ý ban đầu | Cách đo chính xác |
| :--- | :--- | :--- |
| `cameraHeightMeters` | `1.25 m` | Dùng thước dây đo từ mặt đất lên tâm ống kính iPhone khi gắn trên giá đỡ. |
| `pitchOffsetDegrees` | `0.0°` | Đậu xe trên mặt đường phẳng, chỉnh thanh trượt trong app sao cho đường chân trời ảo khớp đường chân trời thật. |
| `horizontalFOVDegrees` | `75°` (Wide) / `115°` (Ultra Wide) | Thông số ống kính chuẩn của iPhone 17 Pro Max. |

## 3. Kiểm tra nhanh độ chính xác (2 mốc 5m và 10m)
1. Đậu xe VF6 ở bãi phẳng, đặt 1 vật mốc (hoặc nhờ người đứng) cách cản trước đúng **5 mét** và **10 mét**.
2. Mở app `VF6Drive3D`, nhìn con số hiển thị trên vật thể:
   - Nếu app báo **xa hơn** thực tế → tăng nhẹ `pitchOffsetDegrees` (hoặc kiểm tra lại `cameraHeightMeters`).
   - Nếu app báo **gần hơn** thực tế → giảm nhẹ `pitchOffsetDegrees`.
3. Khi sai số ở mốc 5m và 10m dưới **±0.5m** là đạt chuẩn để chạy phố và cao tốc!
