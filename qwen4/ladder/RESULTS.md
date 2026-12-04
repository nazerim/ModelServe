# Qwen4 context ladder, 2026-12-04

Server: b12973, UD-Q6_K, f16 KV, `--load-mode mmap`, no MTP, one slot, `LLAMA_ARG_FIT=off`.
Script: `q4-ladder.ps1` (runs from `C:\ModelServe\q4-ladder\`; raw logs in `results\` there).
Each rung: load, confirm `n_ctx_slot`, 20 s idle, one short `2+2` request, stop.
Abort below 400 MiB free on either GPU, or after 10 s without a reading.

Lowest sampled free VRAM in MiB, 5070 Ti / 3080 (about 1 sample per second):

| Split (CUDA0,CUDA1) | 32K | 64K | 128K | 192K |
|---|---|---|---|---|
| default (about 19 blocks on the 5070 Ti, inferred) | 1820 / 4462 | 1452 / 3922 | 636 / 2774 | **FAIL** 295 on 5070 Ti, during load |
| 18,24 | | | 1653 / 2100 | **845 / 968** |
| 17,25 | | | 2333 / 1422 | **FAIL** 314 on 3080, during load |

- Largest passing context: **192K with `-Split 18,24`**. 256K not run: it needs about 1.6 GiB more
  KV cache than 192K, and 192K left about 1.8 GiB free in total.
- KV cache is 25 KiB per token in total (800 / 3200 / 4800 MiB at 32K / 128K / 192K).
- Moving one block to the 3080 moves about 680 MiB of VRAM use.
- All 42/42 layers reported on GPU; about 20.3 GiB (20752 MiB) stays in CPU-mapped memory.
- Idle free on the 5070 Ti before load was 14557 MiB (default runs) and 14895 MiB (split runs):
  desktop use changed by about 340 MiB. Compare layouts with that in mind.
- No `nvlddmkm`/`Display` events in the System log during any rung. Every passing rung answered 4.
- Rehearsal: broken sampler reported, forced breach stopped the server, restore gave 401 without
  and 200 with the key.

Not tested: prompts near the context size, long-run stability, speed (the `2+2` timings are too
short to use), `q8_0` KV, 256K.

## Near-capacity prompts, 2026-12-05 (`run-long.ps1`, official b12973, fit off, split 18,24)

Prompt filled to about 94% of context with 3 codes at 10/50/90% depth; all must be returned.

| Context | KV | Prompt tokens | Codes | Lowest free MiB (5070 Ti / 3080) | Prompt t/s | Decode t/s (end of prompt) |
|---|---|---|---|---|---|---|
| 32K | f16, default split | 28,498 | 3/3 | 1904 / 4456 | 4260 | 95 |
| 192K | f16 | 183,975 | 3/3 | 595 / 948 | 4080 | 80 |
| **256K** | q8_0/q8_0 | 245,801 | 3/3 | **449** / 1082 (below the 512 target) | 3768 | 36 |
| **512K** | q8_0/q8_0, ub 256, `-Ncmoe 8`, split 21,21 | 494,414 | 3/3 | 1097 / 1580 | 834 | 20 |
| **1M** (1,048,576) | q8_0/q8_0, ub 256, `-Ncmoe 25`, split 25,17 | 991,613 | 3/3 | 2160 / 718 | 388 (43 min) | 10.9 |

1M buffers (MiB, CUDA0 / CUDA1): model 1217 / 10674, KV 6528+1632 / 4352+1088, compute 3204 / 3124.

512K: idle 5070 Ti free before load was 15163 MiB (about 480 MiB more than in the evening runs).
With `-Ncmoe 6` it failed during load (268 MiB on the 5070 Ti).

Speeds are single runs; decode is measured over a very short answer. At 256K q8_0 the compute buffer is
1332 / 1392 MiB per GPU, larger than planned.

## KV streaming stage A, 2026-12-05 (fork build 543a6109d, `QWEN4_BIN=qdc`, `LLAMA_KV_STREAM=1`)

f16 attention K/V of the 10 attention layers in pinned host memory (per-device buffer type); indexer stays on GPU.

| 192K f16, split 18,24 | Official, KV on GPU | Streaming |
|---|---|---|
| Codes | 3/3 | 3/3 |
| Streamed K/V | - | 3840 MiB |
| Lowest free MiB (5070 Ti / 3080) | 595 / 948 | 2588 / 3252 |
| Prompt t/s | 4080 | 411 |
| Decode t/s (end of prompt) | 80 | 58 |

Logit parity (llama-perplexity, 16K, f16) with streaming off and on: max KLD 0.000066, mean 0, same top token 100%,
the same figures as the official build against itself. Disk cache build without streaming matched the same way.

## Disk prompt cache, 2026-12-05 (`disk-cache-test.ps1`, qdc build, 32K, `-CacheRam 800`)

Three synthetic ~14-15K-token prompts, hard stop, restart, first prompt again: loaded from disk,
13,918 of 13,922 tokens reused (593 MiB file). Only prompts evicted from the RAM cache reach disk;
what is still in RAM at stop is lost (the shutdown save needs a clean stop, deferred).
With `-CacheRam 64` (smaller than one entry) nothing was written.

## KV streaming prefill staging (M2), 2026-12-05 (build 4f7b45dbf, `LLAMA_KV_STREAM=1 LLAMA_KV_STREAM_STAGE=1`)

16K logit parity: same figures as official against itself; 10.3 s per pass (stage A 42 s, KV on GPU 6.7 s).

192K f16, split 18,24: 3/3 codes, 184,017 tokens, prompt 1219 t/s, decode 58 t/s, lowest free 2196 / 2864 MiB.

256K f16 with streaming + staging: 3/3 codes, 246,208 tokens, 5120 MiB K/V streamed, prompt 1027 t/s,
decode 54 t/s, lowest free 1768 / 2362 MiB.

Evidence note: parity logs were overwritten by later runs; the stage A "42 s per pass" and the build
attributions rest on the coordinator's captured output. The 20 GB reference scores file was deleted.
