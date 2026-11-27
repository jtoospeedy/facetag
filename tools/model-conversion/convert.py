#!/usr/bin/env python3
"""Convert InsightFace MobileFaceNet (w600k_mbf.onnx) to Core ML for FaceTag.

Pipeline: ONNX -> PyTorch (onnx2torch) -> Core ML ML Program (coremltools) with an
image input that does InsightFace's preprocessing, then int8 weight quantization.

    python convert.py                      # convert + validate parity (random inputs)
    python convert.py --fixtures ../../Tests/Fixtures/Private
                                           # also validate on real aligned faces and print
                                           # same-person vs cross-person cosine scores

Nothing derived from the fixture photos is written to disk. See README.md for provenance,
checksums and the license note.
"""

from __future__ import annotations

import argparse
import hashlib
import itertools
import shutil
import sys
import tempfile
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
WEIGHTS = HERE / "weights"
DEFAULT_OUT = REPO / "Sources" / "FacePipelineKit" / "Model" / "MobileFaceNet.mlpackage"

ONNX_NAME = "w600k_mbf.onnx"
DETECTOR_NAME = "det_500m.onnx"
EXPECTED_SHA256 = {
    "buffalo_s.zip": "d85a87f503f691807cd8bb97128bdf7a0660326cd9cd02657127fa978bab8b5e",
    ONNX_NAME: "9cc6e4a75f0e2bf0b1aed94578f144d15175f357bdc05e815e5c4a02b319eb4f",
    DETECTOR_NAME: "5e4447f50245bbd7966bd6c0fa52938c61474a04ec7def48753668a9d8b4ea3a",
}

# InsightFace arcface_onnx.py: this graph has no leading Sub/Mul, so input_mean = input_std
# = 127.5, and blobFromImages(..., swapRB=True) on a BGR image means the network sees RGB.
INPUT_SIZE = 112
INPUT_MEAN = 127.5
INPUT_STD = 127.5
INPUT_NAME = "face"
OUTPUT_NAME = "embedding"
EMBEDDING_DIM = 512

# InsightFace face_align.arcface_dst (112x112 template). Same values as
# FivePointAligner.arcFaceTemplate in the app.
ARCFACE_DST = np.array(
    [[38.2946, 51.6963], [73.5318, 51.5014], [56.0252, 71.7366],
     [41.5493, 92.3655], [70.7299, 92.2041]], dtype=np.float32)


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def check_weights() -> None:
    for name, expected in EXPECTED_SHA256.items():
        path = WEIGHTS / name
        if not path.exists():
            sys.exit(f"missing {path}; see README.md for the download step")
        actual = sha256(path)
        if actual != expected:
            sys.exit(f"sha256 mismatch for {name}: {actual} != {expected}")
        print(f"  ok  {name}  sha256 {actual}")


def to_torch():
    import onnx
    import torch
    from onnx2torch import convert

    model = convert(onnx.load(str(WEIGHTS / ONNX_NAME))).eval()
    example = torch.zeros(1, 3, INPUT_SIZE, INPUT_SIZE)
    with torch.no_grad():
        traced = torch.jit.trace(model, example)
    return traced


def to_coreml(traced, precision):
    import coremltools as ct

    model = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.ImageType(
            name=INPUT_NAME,
            shape=(1, 3, INPUT_SIZE, INPUT_SIZE),
            color_layout=ct.colorlayout.RGB,
            scale=1.0 / INPUT_STD,
            bias=[-INPUT_MEAN / INPUT_STD] * 3,
        )],
        outputs=[ct.TensorType(name=OUTPUT_NAME, dtype=np.float32)],
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=precision,
    )
    return model


def quantize_int8(model):
    import coremltools as ct

    config = ct.optimize.coreml.OptimizationConfig(
        global_config=ct.optimize.coreml.OpLinearQuantizerConfig(
            mode="linear_symmetric", dtype="int8", granularity="per_channel"))
    return ct.optimize.coreml.linear_quantize_weights(model, config=config)


def annotate(model, onnx_sha: str) -> None:
    model.author = "InsightFace (deepinsight/insightface), converted for FaceTag"
    model.license = ("InsightFace pretrained models: non-commercial research use only. "
                     "FaceTag is personal and never distributed.")
    model.short_description = ("MobileFaceNet w600k_mbf (buffalo_s), ArcFace loss. "
                               "112x112 RGB aligned face -> 512-d embedding (not normalized).")
    model.version = "w600k_mbf-int8-1"
    model.input_description[INPUT_NAME] = (
        "112x112 face aligned to the ArcFace 5-point template. Pixel values 0-255; the model "
        "applies (x - 127.5) / 127.5 itself.")
    model.output_description[OUTPUT_NAME] = "1x512 embedding; L2-normalize before cosine similarity."
    model.user_defined_metadata["source_onnx_sha256"] = onnx_sha
    model.user_defined_metadata["source_url"] = (
        "https://github.com/deepinsight/insightface/releases/download/v0.7/buffalo_s.zip")


def dir_size(path: Path) -> int:
    return sum(p.stat().st_size for p in path.rglob("*") if p.is_file())


# MARK: - Validation helpers

def onnx_session(name: str):
    import onnxruntime as ort

    return ort.InferenceSession(str(WEIGHTS / name), providers=["CPUExecutionProvider"])


def onnx_embed(session, rgb_u8: np.ndarray) -> np.ndarray:
    x = (rgb_u8.astype(np.float32) - INPUT_MEAN) / INPUT_STD
    x = np.ascontiguousarray(x.transpose(2, 0, 1)[None])
    return session.run(None, {session.get_inputs()[0].name: x})[0].reshape(-1)


def coreml_embed(model, rgb_u8: np.ndarray) -> np.ndarray:
    from PIL import Image

    out = model.predict({INPUT_NAME: Image.fromarray(rgb_u8, mode="RGB")})
    return np.asarray(out[OUTPUT_NAME], dtype=np.float32).reshape(-1)


def cosine(a: np.ndarray, b: np.ndarray) -> float:
    return float(np.dot(a, b) / (np.linalg.norm(a) * np.linalg.norm(b)))


def load_rgb(path: Path) -> np.ndarray:
    from PIL import Image, ImageOps

    with Image.open(path) as im:
        return np.asarray(ImageOps.exif_transpose(im).convert("RGB"))


# MARK: - SCRFD (det_500m) + norm_crop, re-implemented from InsightFace's scrfd.py /
# face_align.py so no downloaded code is executed.

def scrfd_detect(session, rgb: np.ndarray, det_size: int = 640, threshold: float = 0.5):
    import cv2

    h, w = rgb.shape[:2]
    scale = det_size / max(h, w)
    nh, nw = int(round(h * scale)), int(round(w * scale))
    canvas = np.zeros((det_size, det_size, 3), dtype=np.uint8)
    canvas[:nh, :nw] = cv2.resize(rgb, (nw, nh))
    blob = ((canvas.astype(np.float32) - 127.5) / 128.0).transpose(2, 0, 1)[None]
    outs = session.run(None, {session.get_inputs()[0].name: np.ascontiguousarray(blob)})
    strides, fmc, num_anchors = [8, 16, 32], 3, 2
    boxes, scores, kpss = [], [], []
    for idx, stride in enumerate(strides):
        s = outs[idx].reshape(-1)
        b = outs[idx + fmc].reshape(-1, 4) * stride
        k = outs[idx + 2 * fmc].reshape(-1, 10) * stride
        fh = fw = det_size // stride
        centers = np.stack(np.mgrid[:fh, :fw][::-1], axis=-1).astype(np.float32)
        centers = np.repeat((centers * stride).reshape(-1, 2), num_anchors, axis=0)
        keep = s >= threshold
        c = centers[keep]
        bb = np.stack([c[:, 0] - b[keep, 0], c[:, 1] - b[keep, 1],
                       c[:, 0] + b[keep, 2], c[:, 1] + b[keep, 3]], axis=-1)
        kk = np.stack([c[:, i % 2] + k[keep, i] for i in range(10)], axis=-1).reshape(-1, 5, 2)
        boxes.append(bb); scores.append(s[keep]); kpss.append(kk)
    boxes = np.concatenate(boxes) / scale
    scores = np.concatenate(scores)
    kpss = np.concatenate(kpss) / scale
    order = np.argsort(-scores)
    keep = []
    while order.size:
        i = order[0]
        keep.append(i)
        xx1 = np.maximum(boxes[i, 0], boxes[order[1:], 0])
        yy1 = np.maximum(boxes[i, 1], boxes[order[1:], 1])
        xx2 = np.minimum(boxes[i, 2], boxes[order[1:], 2])
        yy2 = np.minimum(boxes[i, 3], boxes[order[1:], 3])
        inter = np.maximum(0, xx2 - xx1) * np.maximum(0, yy2 - yy1)
        area = lambda j: (boxes[j, 2] - boxes[j, 0]) * (boxes[j, 3] - boxes[j, 1])
        iou = inter / (area(i) + area(order[1:]) - inter)
        order = order[1:][iou <= 0.4]
    return boxes[keep], scores[keep], kpss[keep]


def similarity_transform(src: np.ndarray, dst: np.ndarray) -> np.ndarray:
    """Umeyama (no reflection) least-squares similarity, as skimage SimilarityTransform."""
    n = src.shape[0]
    mu_s, mu_d = src.mean(0), dst.mean(0)
    s0, d0 = src - mu_s, dst - mu_d
    cov = d0.T @ s0 / n
    u, sv, vt = np.linalg.svd(cov)
    d = np.ones(2)
    if np.linalg.det(cov) < 0:
        d[-1] = -1
    r = u @ np.diag(d) @ vt
    var_s = (s0 ** 2).sum() / n
    scale = (sv * d).sum() / var_s
    t = mu_d - scale * r @ mu_s
    return np.hstack([scale * r, t[:, None]])


def norm_crop(rgb: np.ndarray, kps: np.ndarray) -> np.ndarray:
    import cv2

    m = similarity_transform(kps.astype(np.float64), ARCFACE_DST.astype(np.float64))
    return cv2.warpAffine(rgb, m, (INPUT_SIZE, INPUT_SIZE), borderValue=0.0)


def largest_face_crop(det_session, path: Path):
    rgb = load_rgb(path)
    boxes, scores, kpss = scrfd_detect(det_session, rgb)
    if len(boxes) == 0:
        return None
    areas = (boxes[:, 2] - boxes[:, 0]) * (boxes[:, 3] - boxes[:, 1])
    return norm_crop(rgb, kpss[int(np.argmax(areas))])


# MARK: - Swift reference embeddings
#
# Deterministic synthetic patterns that the Swift tests can redraw pixel-for-pixel into a
# BGRA CVPixelBuffer. The reference vectors come from onnxruntime (the original model), so
# the Swift test checks the whole chain: bundle loading, BGRA -> RGB conversion, the
# model's scale/bias, and output decoding. Keep the formulas in sync with
# Tests/FacePipelineKitTests/EmbedderTestBuffers.swift.

REFERENCE_SWIFT = REPO / "Tests" / "FacePipelineKitTests" / "EmbeddingReference.swift"


def synthetic_pattern(variant: int) -> np.ndarray:
    y, x = np.mgrid[:INPUT_SIZE, :INPUT_SIZE].astype(np.int64)
    if variant == 0:
        r, g, b = (x * 2) % 256, (y * 2) % 256, ((x + y) * 3) % 256
    elif variant == 1:
        r, g, b = (255 - y * 2) % 256, ((x * y) // 7) % 256, ((x * 5) ^ (y * 3)) % 256
    else:
        raise ValueError(variant)
    return np.stack([r, g, b], axis=-1).astype(np.uint8)


def write_swift_reference() -> None:
    rec = onnx_session(ONNX_NAME)
    lines = [
        "// Generated by tools/model-conversion/convert.py. Do not edit by hand.",
        "// onnxruntime embeddings (L2-normalized) of EmbedderTestBuffers.pattern(0) and (1),",
        f"// from {ONNX_NAME} sha256 {EXPECTED_SHA256[ONNX_NAME]}.",
        "",
        "enum EmbeddingReference {",
    ]
    for variant in (0, 1):
        v = onnx_embed(rec, synthetic_pattern(variant))
        v = v / np.linalg.norm(v)
        body = ",\n        ".join(", ".join(f"{x:.7g}" for x in v[i:i + 8]) for i in range(0, v.size, 8))
        lines += [f"    static let pattern{variant}: [Float] = [", f"        {body},", "    ]"]
    lines += ["}", ""]
    REFERENCE_SWIFT.write_text("\n".join(lines))
    print(f"   wrote {REFERENCE_SWIFT.relative_to(REPO)}")


# MARK: - Main

def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT)
    parser.add_argument("--fixtures", type=Path, help="Folder of <Person>/*.jpeg photos (never committed)")
    parser.add_argument("--random-inputs", type=int, default=20)
    parser.add_argument("--reference-only", action="store_true",
                        help="Only regenerate the Swift reference embeddings")
    args = parser.parse_args()

    import coremltools as ct

    print("1. Checking weights")
    check_weights()
    if args.reference_only:
        write_swift_reference()
        return

    print("2. ONNX -> PyTorch -> Core ML")
    traced = to_torch()
    fp32 = to_coreml(traced, ct.precision.FLOAT32)
    fp16 = to_coreml(traced, ct.precision.FLOAT16)
    int8 = quantize_int8(fp16)
    onnx_sha = EXPECTED_SHA256[ONNX_NAME]
    for m in (fp32, fp16, int8):
        annotate(m, onnx_sha)

    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        sizes = {}
        for name, m in (("fp32", fp32), ("fp16", fp16), ("int8", int8)):
            p = tmp / f"{name}.mlpackage"
            m.save(str(p))
            sizes[name] = dir_size(p)
        print("   sizes: " + ", ".join(f"{k} {v / 1e6:.2f} MB" for k, v in sizes.items()))

    print("3. Parity vs onnxruntime")
    rec = onnx_session(ONNX_NAME)
    rng = np.random.default_rng(1234)
    inputs = [("random", rng.integers(0, 256, (INPUT_SIZE, INPUT_SIZE, 3), dtype=np.uint8))
              for _ in range(args.random_inputs)]
    crops_by_person: dict[str, list[np.ndarray]] = {}
    if args.fixtures:
        det = onnx_session(DETECTOR_NAME)
        for person_dir in sorted(p for p in args.fixtures.iterdir() if p.is_dir()):
            for photo in sorted(person_dir.iterdir()):
                if photo.suffix.lower() not in {".jpg", ".jpeg", ".png", ".heic"}:
                    continue
                crop = largest_face_crop(det, photo)
                if crop is None:
                    print(f"   no face found in {person_dir.name}/{photo.name}")
                    continue
                crops_by_person.setdefault(person_dir.name, []).append(crop)
                inputs.append((f"face:{person_dir.name}", crop))
    stats = {"fp32": [], "fp16": [], "int8": []}
    for _, rgb in inputs:
        ref = onnx_embed(rec, rgb)
        for name, m in (("fp32", fp32), ("fp16", fp16), ("int8", int8)):
            stats[name].append(cosine(ref, coreml_embed(m, rgb)))
    n_faces = len(inputs) - args.random_inputs
    print(f"   inputs: {args.random_inputs} random + {n_faces} aligned fixture faces")
    for name, vals in stats.items():
        v = np.array(vals)
        print(f"   {name}: cosine vs onnxruntime min {v.min():.5f}  mean {v.mean():.5f}")
    ok = min(stats["fp32"]) >= 0.99 and min(stats["int8"]) >= 0.98
    if not ok:
        sys.exit("parity check FAILED (need fp32 >= 0.99, int8 >= 0.98)")

    if len(crops_by_person) >= 2:
        print("4. Same-person vs cross-person cosine (shipping int8 model, SCRFD + norm_crop)")
        emb = {p: [coreml_embed(int8, c) for c in cs] for p, cs in crops_by_person.items()}
        same = [cosine(a, b) for cs in emb.values() for a, b in itertools.combinations(cs, 2)]
        cross = [cosine(a, b) for p, q in itertools.combinations(emb, 2) for a in emb[p] for b in emb[q]]
        for label, vals in (("same-person", same), ("cross-person", cross)):
            v = np.array(vals)
            print(f"   {label:12s} n={v.size:3d}  min {v.min():.3f}  p5 {np.percentile(v, 5):.3f}  "
                  f"median {np.median(v):.3f}  p95 {np.percentile(v, 95):.3f}  max {v.max():.3f}")
        print(f"   same-person pairs >= 0.60: {np.mean(np.array(same) >= 0.6) * 100:.0f}%   "
              f"cross-person pairs >= 0.60: {np.mean(np.array(cross) >= 0.6) * 100:.0f}%")

    print(f"5. Writing {args.out}")
    if args.out.exists():
        shutil.rmtree(args.out)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    int8.save(str(args.out))
    print(f"   done ({dir_size(args.out) / 1e6:.2f} MB)")

    print("6. Swift reference embeddings")
    write_swift_reference()
    for variant in (0, 1):
        rgb = synthetic_pattern(variant)
        print(f"   pattern{variant}: int8 Core ML vs onnxruntime cosine "
              f"{cosine(onnx_embed(rec, rgb), coreml_embed(int8, rgb)):.5f}")


if __name__ == "__main__":
    main()
