"""Convert the traffic-sign detector (app/src/main/assets/signs/signs_nano_640.onnx, YOLOX-Nano, ml/signs) to Core ML
for the iPhone app, and check the result against the ONNX model.

    python tools/coreml/convert_signs.py <signs_nano_640.onnx> <out/SignsNano.mlpackage>

Runs on macOS (coremltools predicts only there); .github/workflows/coreml-signs.yml runs it on a macOS runner and keeps
the package as an artifact, which is committed as ios/PoiCapture/SignsNano.mlpackage. Same input and output as the
ONNX model: "images" float32 [1, 3, 640, 640] (BGR, 0..255, letterboxed top-left, padding 114) -> "output" float32
[1, 8400, 57] (cx, cy, w, h, objectness, 52 class probabilities), so the app decodes it with the shared SignBoxes.
"""
import sys

import numpy as np
import onnx
import torch
import coremltools as ct
from onnx2torch import convert


def main(src: str, dst: str) -> int:
    model = onnx.load(src)
    inp = model.graph.input[0].name
    torch_model = convert(model).eval()
    rng = np.random.default_rng(7)
    x = (rng.random((1, 3, 640, 640), dtype=np.float32) * 255).astype(np.float32)
    with torch.no_grad():
        traced = torch.jit.trace(torch_model, torch.from_numpy(x))
        ref_torch = traced(torch.from_numpy(x)).numpy()

    ml = ct.convert(
        traced,
        inputs=[ct.TensorType(name="images", shape=(1, 3, 640, 640), dtype=np.float32)],
        outputs=[ct.TensorType(name="output", dtype=np.float32)],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.iOS16,
        compute_precision=ct.precision.FLOAT32,     # the same numbers as the Android app's model
    )
    ml.short_description = "Traffic-sign detector signs_nano_640 (YOLOX-Nano, 52 VNTS classes), converted from ONNX"
    ml.author = "Quet Pho (ml/signs)"
    ml.license = "Model trained on VNTS (CC BY-SA 4.0); see NOTICE"
    ml.input_description["images"] = "BGR 0..255, 640x640, letterboxed top-left, padding 114"
    ml.output_description["output"] = "8400 rows: cx, cy, w, h, objectness, 52 class probabilities"
    ml.save(dst)

    out = ml.predict({"images": x})["output"]
    worst = 0.0
    try:
        import onnxruntime as ort
        ref = ort.InferenceSession(src).run(None, {inp: x})[0]
        print("onnxruntime vs torch: max abs diff", float(np.abs(ref - ref_torch).max()))
    except Exception as e:  # onnxruntime not installable here: compare with the torch conversion only
        print("onnxruntime unavailable:", e)
        ref = ref_torch
    worst = float(np.abs(out - ref).max())
    # what matters to the app: the rows above the objectness threshold, and their scores
    keep = ref[0, :, 4] >= 0.3
    print("rows kept by the reference:", int(keep.sum()), "by Core ML:", int((out[0, :, 4] >= 0.3).sum()))
    print("Core ML vs reference: max abs diff", worst, "on boxes", float(np.abs(out[0, :, :4] - ref[0, :, :4]).max()),
          "on probabilities", float(np.abs(out[0, :, 4:] - ref[0, :, 4:]).max()))
    if float(np.abs(out[0, :, 4:] - ref[0, :, 4:]).max()) > 1e-3 or float(np.abs(out[0, :, :4] - ref[0, :, :4]).max()) > 0.5:
        print("the Core ML model differs from the ONNX model: not usable")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2]))
