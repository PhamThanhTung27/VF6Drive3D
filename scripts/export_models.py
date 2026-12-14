"""
Export CoreML models for VF6Drive3D Full Tesla Edition (iPhone 17 Pro Max / iPad Pro M4).

Usage:
    pip install "numpy<2" "torch==2.5.1" "torchvision==0.20.1" "coremltools>=8.0" ultralytics huggingface_hub
    python scripts/export_models.py
"""

from pathlib import Path
import shutil


MODELS_DIR = Path(__file__).resolve().parent.parent / "models"


def export_yolo11s() -> None:
    from ultralytics import YOLO

    print("[1/2] Exporting YOLOv11s to CoreML (FP16 + built-in NMS, high-accuracy)...")
    model = YOLO("yolo11s.pt")
    exported_path = Path(
        model.export(
            format="coreml",
            nms=True,
            half=True,
            imgsz=640,
        )
    )
    target = MODELS_DIR / "yolo11s.mlpackage"
    if target.exists():
        shutil.rmtree(target)
    shutil.move(str(exported_path), str(target))
    print(f"    Saved -> {target}")


def download_depth_anything_v2() -> None:
    from huggingface_hub import snapshot_download

    print("[2/2] Downloading Apple's official DepthAnythingV2Small CoreML model...")
    tmp_dir = MODELS_DIR / "_tmp_depth_anything_v2_small"
    if tmp_dir.exists():
        shutil.rmtree(tmp_dir)

    snapshot_download(
        repo_id="apple/coreml-depth-anything-v2-small",
        local_dir=str(tmp_dir),
        allow_patterns=["*DepthAnythingV2SmallF16.mlpackage*"],
    )

    downloaded = tmp_dir / "DepthAnythingV2SmallF16.mlpackage"
    target = MODELS_DIR / "DepthAnythingV2SmallF16.mlpackage"
    if target.exists():
        shutil.rmtree(target)
    shutil.move(str(downloaded), str(target))
    shutil.rmtree(tmp_dir, ignore_errors=True)
    print(f"    Saved -> {target}")


if __name__ == "__main__":
    MODELS_DIR.mkdir(parents=True, exist_ok=True)
    export_yolo11s()
    download_depth_anything_v2()
    print("\nDone! Both .mlpackage folders are ready in models/.")
