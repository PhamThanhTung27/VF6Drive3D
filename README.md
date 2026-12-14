# VF6Drive3D — Real-Time 3D Driving View (iPhone 17 Pro Max / iPad Pro M4)

Dự án ứng dụng hiển thị không gian lái xe 3D thời gian thực (**60 FPS**, phong cách Tesla FSD + Bản đồ 3D Hybrid) chạy hoàn toàn **local** cho xe **VinFast VF6 Plus**, tối ưu trước cho **iPhone 17 Pro Max (A19 Pro)** (tận dụng MultiCam Ultra Wide 120° + Wide 24mm cùng GPS/IMU) và sẵn sàng mở rộng sang **iPad Pro M4 + USB-C UVC 360°**.

## Kiến trúc hệ thống

```text
[iPhone 17 Pro Max MultiCam] (hoặc External USB-C UVC 4-Cam 2×2 trên iPad Pro M4)
  ├── Ultra Wide 120° (gần, 2 bên lề) ──┐
  └── Wide 24mm (nhìn xa 10–45m) ───────┴──► VisionPipeline (CoreML / ANE, ~30 FPS)
                                               ├── YOLOv11n (ô tô, xe máy, người đi bộ)
                                               └── Depth Anything V2 Small (FP16)
                                                         │
[GPS + IMU Gravity (CoreLocation / CoreMotion)] ─────────┼──► Projector3D (Pinhole + Depth Fusion)
                                                         │      └── ObjectTracker (1-to-1 + Cross-Lens Fusion)
                                                         ▼
                                               DrivingMapBackgroundView (MapKit 3D Dark Mode)
                                                         +
                                               DrivingWorldView (RealityKit, 60 FPS)
                                                 ├── Mô hình 3D xe VF6 (`vf6.usdz` hoặc mẫu VF6)
                                                 ├── Vật thể 3D + Nhãn khoảng cách (m) + Cảnh báo cự ly
                                                 ├── Quỹ đạo lái uốn cong theo yawRateRadPerSec
                                                 └── DrivingHUDView (Map 3D / Pure 3D, PiP, Hiệu chuẩn)
```

## Cấu trúc thư mục

- `VF6Drive3D/` — Mã nguồn Swift (SwiftUI + AVFoundation + CoreML + RealityKit + MapKit)
  - `Capture/CameraFeedConfig.swift`: Cấu hình `CameraExtrinsics` 360°, vùng cắt ROI và chế độ nguồn cam.
  - `Capture/MultiCamManager.swift`: Thu đồng thời 2 cam (Ultra Wide + Wide) trên iPhone 17 Pro Max, tự nhận USB-C UVC nếu cắm Capture Card, fallback 1 cam trên iPad.
  - `Capture/TelemetryManager.swift`: Đọc tốc độ/tọa độ/hướng GPS và tính góc nghiêng/tốc độ xoay thân xe từ vector trọng lực IMU.
  - `AI/VisionPipeline.swift`: Chạy song song `yolo11n.mlpackage` + `DepthAnythingV2SmallF16.mlpackage` trên Neural Engine với hiệu chuẩn tỷ lệ độ sâu động (online scale calibration).
  - `AI/Projector3D.swift`: Phép chiếu pinhole chính xác + hợp nhất Depth/IPM + tính khoảng cách thực từ cản/thân xe VF6 + `ObjectTracker` 1-to-1 chống nhấp nháy đa ống kính.
  - `Scene3D/DrivingWorldView.swift`: Dựng cảnh 3D 60 FPS (nội suy mượt, nhãn khoảng cách `m` nổi, vạch quỹ đạo cong theo góc lái, cảnh báo màu theo cự ly, hỗ trợ `vf6.usdz`).
  - `UI/DrivingMapBackgroundView.swift`: Nền bản đồ thành phố 3D dark-mode (Apple MapKit 3D) tự xoay theo hướng GPS/la bàn.
  - `UI/DrivingHUDView.swift`: Giao diện HUD tối giản (chuyển nhanh *Map 3D / Pure 3D*, *Cam PiP*, *Hiệu chuẩn* tự lưu `UserDefaults`).
- `project.yml` — Cấu hình **XcodeGen** sinh tự động `VF6Drive3D.xcodeproj`.
- `.github/workflows/build-ios.yml` — Workflow **GitHub Actions (`macos-15`)** tự build `VF6Drive3D.ipa` ngay cả khi code trên Windows.
- `scripts/export_models.py` — Script Python xuất `yolo11n.mlpackage` và tải `DepthAnythingV2SmallF16.mlpackage`.
- `docs/CALIBRATION.md` — Hướng dẫn gắn máy và hiệu chuẩn khoảng cách thực tế trên xe VF6.

## Cách build & cài lên iPhone 17 Pro Max

### Cách A: Build trực tiếp trên máy Mac (Xcode 16+)
1. **Xuất 2 model CoreML:**
   ```bash
   python3 -m venv .venv
   source .venv/bin/activate
   pip install ultralytics huggingface_hub coremltools
   python scripts/export_models.py
   ```
2. **Sinh project Xcode bằng XcodeGen:**
   ```bash
   brew install xcodegen
   xcodegen generate
   open VF6Drive3D.xcodeproj
   ```
3. Chọn Team (Apple ID của bạn) trong **Signing & Capabilities**, chuyển scheme sang **Release** và bấm **Run** lên iPhone 17 Pro Max.

### Cách B: Code trên Windows & Build không cần máy Mac (GitHub Actions)
1. Push dự án lên GitHub.
2. Vào tab **Actions → Build iOS IPA (VF6Drive3D) → Run workflow** (bật tùy chọn `bundle_coreml_models` để đóng gói luôn cả `YOLOv11n` + `DepthAnythingV2SmallF16`).
3. Tải file `VF6Drive3D.ipa` từ mục **Artifacts** về Windows, cắm cáp iPhone 17 Pro Max và cài bằng **Sideloadly** hoặc **AltServer**.

### Thay mô hình 3D VF6 thật
- Đặt file `vf6.usdz` vào `VF6Drive3D/Scene3D/Assets3D/` và chạy lại `xcodegen generate` (nếu chưa có, app tự hiển thị mô hình SUV VF6 cách điệu có dải LED cánh chim).
