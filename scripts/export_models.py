"""
Export CoreML models for VF6Drive3D (iPhone 17 Pro Max / iPad Pro M4).

Usage:
    pip install ultralytics huggingface_hub coremltools
    python scripts/export_models.py
"""

from pathlib import Path
import shutil


MODELS_DIR = Path(__file__).resolve().parent.parent / "models"


def export_yolo11n() -> None:
    from ultralytics import YOLO

    print("[1/2] Exporting YOLOv11n to CoreML (FP16 + built-in NMS)...")
    model = YOLO("yolo11n.pt")
    exported_path = Path(
        model.export(
            format="coreml",
            nms=True,
            half=True,
            imgsz=640,
        )
    )
    target = MODELS_DIR / "yolo11n.mlpackage"
    if target.exists():
        shutil.rmtree(target)
    shutil.move(str(exported_path), str(target))
    print(f"    Saved -> {target}")


def download_depth_anything_v2() -> None:
    from huggingface_hub import snapshot_download

    print("[2/2] Downloading Apple's official DepthAnythingV2Small CoreML model...")
    target_dir = MODELS_DIR / "depth_anything_v2_small"
    snapshot_download(
        repo_id="apple/coreml-depth-anything-v2-small",
        local_dir=str(target_dir),
        allow_patterns=["*DepthAnythingV2SmallF16.mlpackage*"],
    )
    print(f"    Downloaded -> {target_dir}")


if __name__ == "__main__":
    MODELS_DIR.mkdir(parents=True, exist_ok=True)
    export_yolo11n()
    download_depth_anything_v2()
    print("\nDone! Drag both .mlpackage folders into your Xcode project.")
