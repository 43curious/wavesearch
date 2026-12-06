# CLAP inference experiments (2026-12-06)

Measurements for proposed issues 3 (CoreML execution provider) and 5 (batched
inference). Neither changed the application: CPU inference with one window per
call remains.

## Setup

Apple M5 Pro (6 performance + 12 efficiency cores), macOS 27, ONNX Runtime
1.29.0 from the PyPI wheel (the pinned GitHub archive was unavailable; see
[runtime download availability](../../core/models/README.md#runtime-download-availability)),
the verified `muzaiten/clap-htsat-base-onnx` audio model. A standalone C
program linked `core/src/onnx_bridge.c`, which had a temporary option to append
an execution provider and accept `[N,480000]` inputs, and embedded the 40
ESC-50 relevance clips as one 10-second 48 kHz window each. Times exclude the
first window. Fidelity compares each vector with the CPU vector by cosine.

## CoreML execution provider

CoreML claimed 1,345 of 1,738 graph nodes in 164 partitions; ONNX Runtime ran
the rest on CPU.

| Configuration | Session open | ms/window | Min / mean cosine to CPU |
| --- | ---: | ---: | --- |
| CPU, 2 threads (app default) | 0.2 s | 73 | — |
| CoreML ALL, NeuralNetwork | 13.9 s | 141 | −0.031 / 0.619 |
| CoreML CPU+Neural Engine, NeuralNetwork | 13.4 s | 111 | 0.112 / 0.833 |
| CoreML CPU+GPU, NeuralNetwork | 12.0 s | 140 | 0.999999 / 1.000000 |
| CoreML MLProgram (ALL, CPU+GPU, CPU+NE, CPU only) | failed: model execution plan error −14 | — | — |

The Neural Engine configurations change embeddings beyond use (reduced
precision); the GPU configuration preserves them but is about twice as slow
as CPU and compiles for 12 s per session. CoreML was not adopted.

## Batching and threads

| Threads | Batch 1 | Batch 4 | Batch 8 |
| ---: | ---: | ---: | ---: |
| 2 | 74.6 ms | 69.8 ms | 72.7 ms |
| 4 | 44.3 ms | 42.4 ms | 43.3 ms |
| 8 | 35.6 ms | 36.4 ms | 33.5 ms |

Milliseconds per window. Batched vectors are bit-identical to batch 1. Batching
gains at most about 6%, within run-to-run variation, while multiplying input
memory (1.9 MB per window) and coarsening cancellation, so it was not adopted.
Intra-op threads matter more: 1 thread took 85 ms and 6 threads 41 ms per
window with identical vectors. Raising the app's two refinement threads trades
background throughput against foreground CPU and was left unchanged.
