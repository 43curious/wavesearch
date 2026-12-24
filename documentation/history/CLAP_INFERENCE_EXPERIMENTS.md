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
| CPU, 2 threads | 0.2 s | 73 | — |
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
window with identical vectors. At the time the macOS app used one thread and the
Qt app two; neither was changed. The follow-up below supersedes this.

## Concurrent files and priority (2026-12-24)

ONNX Runtime 1.32.0 on the same host, measured through the Python API on a machine
with other work running, so treat the figures as approximate. Every configuration
produced identical vectors.

| Priority | Threads × files at once | ms/window |
| --- | --- | ---: |
| Background | 1 × 1 (previous macOS app) | 337–541 |
| Utility | 2 × 4 (current) | about 55 |
| Normal | 2 × 1 | 66.6 |
| Normal | 1 × 4 | 33.9 |
| Normal | 2 × 4 | 28.6 |
| Normal | 1 × 8 | 21.0 |

Background priority used about as much CPU time per window as utility priority
(about 200 ms); it only spread it over the slowest cores. Each additional file in
flight adds about 30–50 MiB. Four files at two threads were chosen as the limit
for work that runs behind the user's own applications.

Indexing 250 ESC-50 clips and running 50 judged queries through the core at
normal priority went from 22.8 s to 9.4 s (CPU 40.6 s to 38.9 s, peak RSS 1,264
to 1,277 MB) with identical English and Spanish rankings.

## Text input length (2026-12-24)

The text model spent most of its time on padding: a query of up to eight tokens
took 16 ms at the declared 77 tokens and about 4.3 ms at eight, with bit-identical
vectors at every length tested. About a fifth of one audio inference is the
spectrogram computed as convolutions inside the model; computing it natively would
need a different model file and was not attempted.
