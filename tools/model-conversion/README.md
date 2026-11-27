# Face embedding model: provenance and conversion

FaceTag's embedder is `Sources/FacePipelineKit/Model/MobileFaceNet.mlpackage`, an int8 Core ML conversion of **InsightFace MobileFaceNet `w600k_mbf`**. It's ArcFace-loss, trained on WebFace600K, and outputs a 512-d embedding. It's the recognition model in InsightFace's `buffalo_s` pack. Xcode compiles it into the FacePipelineKit framework as `MobileFaceNet.mlmodelc`, and `CoreMLFaceEmbedder` loads it from there.

## License

> **InsightFace's pretrained models are available for non-commercial research purposes only.**

FaceTag is a personal, never-distributed app, which is within those terms. If that ever changes, this model has to be replaced.

## Provenance

| File | Source | sha256 |
|---|---|---|
| `buffalo_s.zip` | https://github.com/deepinsight/insightface/releases/download/v0.7/buffalo_s.zip | `d85a87f503f691807cd8bb97128bdf7a0660326cd9cd02657127fa978bab8b5e` |
| `w600k_mbf.onnx` (inside the zip) | recognition model | `9cc6e4a75f0e2bf0b1aed94578f144d15175f357bdc05e815e5c4a02b319eb4f` |
| `det_500m.onnx` (inside the zip) | SCRFD detector, used only for validation here | `5e4447f50245bbd7966bd6c0fa52938c61474a04ec7def48753668a9d8b4ea3a` |

`convert.py` checks all three hashes before doing anything.

## Preprocessing (from InsightFace `model_zoo/arcface_onnx.py`)

- The graph has no leading `Sub`/`Mul`, so `input_mean = input_std = 127.5`.
- `cv2.dnn.blobFromImages(..., swapRB=True)` on a BGR image means the network sees **RGB**.
- The input is 112×112, aligned to `face_align.arcface_dst`. That's the same five points as `FivePointAligner.arcFaceTemplate`.

The Core ML model has an `ImageType` input named `face`: 112×112, RGB, `scale = 1/127.5`, `bias = −1`. It therefore takes a 112×112 BGRA `CVPixelBuffer` with plain 0–255 values, and Core ML does the channel swap and normalization. The output is `embedding`, 1×512 float32, **not** normalized; `CoreMLFaceEmbedder` L2-normalizes it.

## Steps

```sh
cd tools/model-conversion
/opt/homebrew/bin/python3.11 -m venv .venv          # gitignored
source .venv/bin/activate
pip install -r requirements.txt
mkdir -p weights && cd weights                       # gitignored
curl -LO https://github.com/deepinsight/insightface/releases/download/v0.7/buffalo_s.zip
unzip buffalo_s.zip && cd ..
python -I convert.py                                 # convert + parity on random inputs
python -I convert.py --fixtures ../../Tests/Fixtures/Private   # + real faces and score study
```

`convert.py` does the following:
1. Checks the hashes.
2. Converts ONNX → PyTorch (`onnx2torch`) → a traced Core ML ML Program (`minimum_deployment_target = iOS17`).
3. Builds fp32, fp16 and **int8** variants. The int8 one uses `linear_quantize_weights`, `linear_symmetric`, per-channel, on top of fp16 compute.
4. Validates each against onnxruntime.
5. Writes the int8 package.
6. Regenerates `Tests/FacePipelineKitTests/EmbeddingReference.swift`: onnxruntime embeddings of two synthetic patterns. The Swift tests redraw those patterns into BGRA buffers to check bundle loading, the channel order and the normalization end to end.

Nothing derived from the fixture photos is saved.

The `RuntimeWarning: invalid value encountered in cast` during quantization is expected. `w600k_mbf` has pruned output channels whose weights are all zero (for example 42 of 128 in the first conv). Their per-channel scale is 0, so they dequantize back to exactly 0. The parity numbers below confirm nothing is lost.

## Results (2026-11-24)

| Variant | Size | Cosine vs onnxruntime (20 random + 20 aligned fixture faces) |
|---|---|---|
| fp32 | 13.69 MB | min 1.00000, mean 1.00000 |
| fp16 | 6.91 MB | min 0.99997, mean 0.99998 |
| **int8 (shipped)** | **3.57 MB** | **min 0.99497, mean 0.99749** |

The pass criteria are fp32 ≥ 0.99 and int8 ≥ 0.98.

Score study: the shipped int8 model, run on the owner's fixture photos with SCRFD detection and `norm_crop`. These are full-resolution phone photos, not glasses frames.

| Pairs | n | min | p5 | median | p95 | max |
|---|---|---|---|---|---|---|
| Same person | 90 | 0.342 | 0.423 | 0.588 | 0.850 | 0.904 |
| Different people | 100 | −0.057 | −0.016 | 0.072 | 0.183 | 0.194 |

42% of single same-person pairs reach the 0.60 threshold; no cross-person pair does. The matcher takes the best score over a person's 3–5 enrollment embeddings, so its hit rate is higher than the per-pair figure.
