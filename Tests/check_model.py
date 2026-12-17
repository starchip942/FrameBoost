"""Runs the bundled RIFE Core ML model on two real frames and compares the result
with the PyTorch output (expected_t04.png, made from the original RIFE 4.26 weights)."""
import sys
from pathlib import Path

import coremltools as ct
import numpy as np
from PIL import Image

here = Path(__file__).parent
model_path = here.parent / "Resources" / "RIFE.mlpackage"
f1 = Image.open(here / "f1.png").convert("RGB")
f2 = Image.open(here / "f2.png").convert("RGB")
expected = np.asarray(Image.open(here / "expected_t04.png").convert("RGB")).astype(np.float32)

ok = True
for name, units in (("GPU", ct.ComputeUnit.CPU_AND_GPU), ("CPU", ct.ComputeUnit.CPU_ONLY)):
    model = ct.models.MLModel(str(model_path), compute_units=units)
    out = model.predict({"img0": f1, "img1": f2, "timestep": np.array([0.4], dtype=np.float16)})["output"]
    got = np.asarray(out.convert("RGB")).astype(np.float32)
    mse = float(np.mean((got - expected) ** 2))
    psnr = 99.0 if mse == 0 else 10 * np.log10(255 ** 2 / mse)
    print(f"{name}: PSNR vs PyTorch = {psnr:.1f} dB, max diff = {np.abs(got - expected).max():.0f}")
    if psnr < 35:
        ok = False

# a second size, to check that flexible sizes work
big1 = f1.resize((640, 320)); big2 = f2.resize((640, 320))
out = ct.models.MLModel(str(model_path), compute_units=ct.ComputeUnit.CPU_AND_GPU).predict(
    {"img0": big1, "img1": big2, "timestep": np.array([0.5], dtype=np.float16)})["output"]
print("640x320 output size:", out.size)
if out.size != (640, 320):
    ok = False

sys.exit(0 if ok else 1)
