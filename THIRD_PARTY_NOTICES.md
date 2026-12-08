# Third-party notices

Mac Voice Isolator's own code is MIT licensed (see [LICENSE](LICENSE)). The build
downloads, and release builds include, the following third-party components.

| Component | Used for | License |
|---|---|---|
| [libASPL](https://github.com/gavv/libASPL) v3.1.2 | Virtual microphone driver framework | MIT, Copyright (c) Victor Gaydov and contributors |
| [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) v2.0.3 | Streaming model runtime (C API, static libraries) | Apache-2.0 |
| [ONNX Runtime](https://github.com/microsoft/onnxruntime) (bundled in sherpa-onnx) | Neural network inference | MIT, Copyright (c) Microsoft Corporation |
| [DPDFNet](https://github.com/ceva-ip/DPDFNet) (`dpdfnet2_48khz_hr.onnx`) | Background noise removal model | Apache-2.0 |
| [VoxLock](https://github.com/arbazsiddiqui/voxlock) (`enroll.onnx`, `chunk_int8.onnx`) | Target-speaker voice isolation model | Apache-2.0 |
| `sherpa-onnx-c-api.h` (vendored in `App/Sources/CSherpaOnnx`) | C API header | Apache-2.0 |

## VoxLock NOTICE

```
VoxLock
Copyright 2026 Arbaz Siddiqui

The VoxLock model weights are fine-tuned from the REAL-TSE tfmap_context_causal_100 baseline checkpoint, trained by
Ke Zhang and released through the REAL-TSE WeSep project (https://github.com/REAL-TSE/wesep-real-tse). Ke Zhang has
confirmed that the inference code he wrote and the parameters he trained are available under Apache-2.0. This
notice is attribution only and does not imply endorsement by the REAL-TSE organizers.
```

Full license texts: [MIT](https://opensource.org/license/mit),
[Apache-2.0](https://www.apache.org/licenses/LICENSE-2.0).
