# FrameBoost

iPad app that makes videos smoother and sharper, all on the device.

1. **Frame interpolation:** RIFE 4.26 in half precision (fp16), through Core ML. Any frame rate to any frame rate (24 → 60, 30 → 60, 30 → 120…). Scene cuts are spotted and not blended.
2. **Upscaling:** Apple's machine-learning super resolution (VideoToolbox, iPadOS 26), ×2 or ×4, then a Lanczos resize to the exact 1080p / 2K / 4K size. If Apple's upscaler can't do a size, it uses Lanczos only.

Interpolation runs first, at the original size, because RIFE is much cheaper on small frames and the result looks the same. The audio is copied over untouched. Output: HEVC `.mov`.

## Build

GitHub Actions builds an unsigned `FrameBoost.ipa` on every push (Actions → latest run → `FrameBoost-ipa`). It also checks that the Core ML model matches the original PyTorch RIFE.

Needs iPadOS 26.

## Files

- `Sources/` – the app (SwiftUI)
- `Resources/RIFE.mlpackage` – RIFE 4.26, converted with coremltools 9 (flexible size, inputs padded to multiples of 64)
- `Tests/check_model.py` – model check run in CI; `Tests/ifnet_export_reference.py` – the export version of RIFE's network

RIFE by hzwer, MIT license.
