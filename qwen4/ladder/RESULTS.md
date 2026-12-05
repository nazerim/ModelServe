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

## 1M q8_0 (KV in VRAM, ncmoe 25, split 25,17): prefill by depth

From the passing run's server log. Speed per ~128K step / cumulative time.

| Reached | 128K | 256K | 384K | 512K | 640K | 768K | 896K | 991K |
|---|---|---|---|---|---|---|---|---|
| step t/s | 420 | 417 | 418 | 395 | 384 | 365 | 354 | 343 |
| minutes | 5.2 | 10.4 | 15.7 | 21.2 | 26.9 | 32.9 | 39.0 | 42.6 |

Decode by depth was not measured (about 13.6 t/s near empty from a 2-token reply, 10.9 at the end).
Free VRAM at 1M: 2160 / 718 MiB.

## 1M f16 KV streaming (qdc, staging off), label `kvs1M`: PASS

ncmoe 16, split 25,17, ub 256, f16 K/V 20480 MiB pinned host. 991,071-token prompt, 3/3 codes.
Prompt 270 t/s average over the whole prompt (3666 s); decode 25.5 t/s on a 24-token reply (rough).
Minimum free VRAM 3254 / 6149 MiB (5070 Ti / 3080). Expert blocks could move back to the GPUs.

| Reached | 128K | 256K | 384K | 512K | 640K |
|---|---|---|---|---|---|
| step t/s | 275 | 306 | 288 | 275 | 265 |

PCIe at run time: 5070 Ti gen4 x16, 3080 gen4 x4.

## Clean stop, real qdc server (32K, `-CacheRam 800`, synthetic prompts): PASS

`stop.cmd` -> `flush: CONFIRMED` (shutdown save of a 13,924-token prompt; cache files 2 -> 4, 0.6 -> 1.9 GB).
After restart all three prompts were reused (13,918-15,418 cached tokens, 4 evaluated each). A second stop with
nothing new to save reported `save NOT VERIFIED` (expected). Cosmetic: the exit code prints empty.
`-Immediate` during a flush is covered by fixture T39f only.

## 512K f16 KV streaming, all experts on GPU (qdc): ub256 unstaged PASS (`s512u256`)

split 18,24, ncmoe 0. 494,128-token prompt, 3/3 codes. Prompt 419 t/s (whole-prompt average); decode 45.8 t/s
(short reply). Minimum free VRAM 1320 / 2141 MiB. Worst-case normal desktop use.

512K same layout, ub512 unstaged (`s512u512`): PASS, 3/3, 494,300 tokens, prompt 436 t/s, decode 45.7 (short),
min free 749 / 1385. ub512 staged at 18,24 (`s512st-fit`): LOW-VRAM abort at load (5070 Ti 227 MiB).
ub512 staged 17,25 (`s512st1725-fit`): LOW-VRAM (3080 291 MiB). Trying ub256 staged 17,25.

512K ub256 staged 18,24 (`s512st1824`): PASS, 3/3, prompt 354 t/s average, decode 46.1, min free 634 / 1117.
Prefill t/s by 64K segment (from the server log):

| Run | 64K | 128K | 192K | 256K | 320K | 384K | 448K | 482K |
|---|---|---|---|---|---|---|---|---|
| ub256 unstaged | 319 | 489 | 473 | 443 | 433 | 423 | 413 | 404 |
| ub512 unstaged | 328 | 501 | 486 | 464 | 464 | 451 | 429 | 408 |
| ub256 staged | 1235 | 705 | 492 | 377 | 307 | 258 | 222 | 200 |

Staging wins only up to about 192K; a depth cut-off (`LLAMA_KV_STREAM_STAGE_MAX`) is being added.

512K ub256 unstaged repeat (`d512u256`; meant as a depth run, but a `-Depth` naming bug ran a normal probe):
PASS, prompt 414 t/s, decode 46.0, min free 1652 / 2141.

## 512K compact indexer + staging cut-off 172032 (`s512hyb`, build 3287fc388): PASS

3/3, prompt 425 t/s average, 34K reached at 23.5 s, decode 45.8, min free 1414 / 2461.
Segments: 64K 1224, 128K 705, 192K 456, 256K 360, 320K 354, 384K 342, 448K 328, 482K 313.
Above the cut-off it is 20-25% slower than the non-compact unstaged run; cause under investigation.
Restore test (`indexer-restore-test.ps1`): a prompt restored from disk after restart matched a fresh run exactly.
Fit checks (3287fc388, compact indexer, 18,24, all experts on GPU): 1M ub256 unstaged PASS, free 1558 / 2577;
512K ub512 staged PASS, free 693 / 1735. Rungs only, no long prompt yet.
Opus diagnosis: staged runs reallocate compute buffers on every ubatch (about 1,930 `graph reallocation` lines;
0 in unstaged runs), forcing a two-GPU sync per step; all staged speeds so far carry this penalty.

## 32K parity (ub512), base official b12973

| Binary / mode | Max KLD | Same top-1 |
|---|---|---|
| official self; `4f7b45dbf`; `3287fc388` off and compact indexer | 0.000067 | 100% |
| `6aea08ce6` (relaxed sparse FA gate), every mode incl. env unset | 1.69 | 97.6% | 

The gate relaxation was reverted. 16K parity does not cover this; use 32K or more.

## Dense vs sparse FlashAttention (temporary force switch, ub512 unless noted, KV streaming off)

Reference = fork forced dense (matches official at 32K).

| Test | Max KLD | Same top-1 | PPL test / ref |
|---|---|---|---|
| B forced dense, 32K | 0.000067 | 100% | identical |
| A forced sparse, 32K (VRAM K/V) | 1.40 | 97.1% | 2.365 / 2.360 |
| C official b12973 as shipped, 64K | 9.71 | 97.7% | 1.914 / 1.913 |
| C2 fork forced sparse, 64K | 2.16 | 97.7% | 1.913 / 1.913 |
| D official, 16K, ub1 (decode path) | 1.66 | 95.7% | ratio within error |

So the stock sparse paths (prefill above ~33K, decode) give different output from dense, with equal
perplexity. Defect vs numerical sensitivity is not yet decided.

### Exact one-cell oracle (`test-backend-ops -p sparse_oracle`, patch `build/sparse-fa-oracle.patch`)

12/12 pass on both GPUs with sparse forced and with dense forced (kv 32768 / 33280 / 65536; 1, 8, 512 queries;
rows on compaction and tile edges; plus 2051-row sets). No dropped, mis-indexed or leaked cell found: the sparse
kernel's output difference from dense is consistent with arithmetic order amplified by QSA top-k near-ties.
Not covered: off-by-one counts in the 2051-row mode cancel by construction.

## 512K, build 4575419d7 (realloc fix), compact indexer, staged everywhere, all experts on GPU: PASS

split 18,24, f16, 3/3 codes, 0 graph reallocations.

| Prefill t/s by depth | 34K | 64K | 128K | 192K | 256K | 320K | 384K | 448K | 482K | whole |
|---|---|---|---|---|---|---|---|---|---|---|
| ub512 staged (`s512new-st512`) | 2920 | 2536 | 1507 | 1058 | 816 | 664 | 560 | 483 | 433 | 765 |
| ub256 staged (`s512new-st256`) | 2077 | 1670 | 883 | 599 | 453 | 365 | 306 | 263 | 235 | 425 |
| ub512 unstaged (old build) | | 328 | 501 | 486 | 464 | 464 | 451 | 429 | 408 | 436 |

Decode 46 (short reply). Min free: ub512 659 / 1705 MiB, ub256 866 / 2461.

## build df22210ee (GPU visibility mask), compact indexer, staged, all experts on GPU: both PASS 3/3, 0 reallocs

| Run | 34K | 64K | 128K | 192K | 256K | 384K | 482K | 786K | 917K | whole | decode (short) | min free |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 512K ub1024, 17,25 (`s512st1024`) | 3607 | 3361 | 2295 | 1686 | 1330 | 937 | 724 | | | 1247 | 45.3 | 706 / 571 |
| 1M ub512, 18,24, STAGE_MAX 196608 (`s1m-st512`) | 2968 | 2559 | 1512 | 1058 | 449 | 431 | ~420 | 505 cum | 481 cum | 469 | 34.9 | 644 / 1801 |

(1M columns above 512K are cumulative averages from the log; 64K-segment values are the earlier columns.)
Fit rungs: 1M ub256 cut 196608 1639/2703; 512K ub512 staged 1163/2249; 512K ub1024 18,24 LOW-VRAM (373).

## Query tiling `d2faf5a71`: FAILS 32K parity (ub512), not deployed

| Mode | Max KLD | Same top-1 | Reallocations |
|---|---|---|---|
| env unset | 0.000067 | 100% | 0 |
| STAGE, tile 128 / 384 / 128 + cut 8192 | 2.16 / 1.90 / 2.16 | 97.5% | 127 each |
| STAGE, tile 512 (one tile = whole ubatch) | 1.22 | 97.8% | 127 |
| no staging, tile 256 | 1.01 | 97.5% | 127 |

One tile equal to the ubatch also fails, so the tiled path itself differs (not only the combining of tiles).
Reallocation: reserve graph 5890/5470 nodes, real 6266.

## Fresh-reboot baseline (build df22210ee; free before load 15168 / 20226, ~350 MiB more on the 5070 Ti)

Fits (staged, compact indexer, all experts): 512K ub1024 18,24 640/1307; 17,25 1326/633; 1M ub512 cut 196608
1209/1831; 896K ub512 cut 393216 925/1723; 896K staged-all ub512: LOW-VRAM.

| Run (PASS 3/3, 0 reallocs) | 34K | 64K | 128K | 256K | 384K | 448K | 512K | 640K | 768K | 846K | whole | decode | min free |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 896K ub512 18,24 cut 393216 (`rb896st`) | 3011 | 2584 | 1515 | 818 | 559 | 423 | 413 | 398 | 382 | 376 | 536 | 36.8 | 943 / 1685 |
| 512K ub1024 17,25 staged all (`rb512st1024`) | 3563 | 3331 | 2291 | 1328 | 936 | 811 | ~732 (482K) | | | | 1246 | 45.3 | 1172 / 571 |

The 512K repeat matches the pre-reboot run (1247 / 45.3).

## MTP at 32K, official b12973 started directly (`mtp-test.ps1`), all on GPU, 300-token greedy replies

| Arm | Decode code / summary (t/s) | Gain | Drafts accepted (code / summary) |
|---|---|---|---|
| none | 102.5 / 102.5 | | |
| draft-mtp, n-max 1 | 112.5 / 110.3 | +8-10% | 147/152 / 144/155 |
| n-max 2 | 112.1 / 118.1 | +9-15% | 176/245 / 180/236 |
| n-max 3 | 108.2 / 107.1 | +5% | 191/322 / 189/328 |

Recall of 3 codes correct in every arm. VRAM cost about 1.25 GiB, all on the 3080 (draft KV 64 + indexer 16 MiB,
compute 235 MiB, weights ~0.9 GiB). Gain is far below what ~95% acceptance should give: a verify+draft cycle of
2 tokens takes ~17.5 ms against 9.8 ms for one token.

## Tiling after the fusion fix (`d74639f4f`), 32K

| Comparison | Max KLD | Same top-1 | PPL |
|---|---|---|---|
| official ub128 vs official ub512 | 1.18 | 96.9% | 2.365 vs 2.361 |
| tile 128 (ub512) vs official ub512 | 1.39 | 97.0% | 2.363 vs 2.361 |
| tile 128 vs official ub128 | 1.41 | 96.9% | |
| tile 512 (one tile) vs official ub512 | 0.000067 | 100% | equal |

Stock output depends on ubatch size by the same amount, so multi-tile runs are judged on PPL and retrieval.
Open: one graph reallocation per ubatch in tiled graphs.

MTP settings, n-max 2 unless noted (code / summary t/s): `-bs` 124 / 129 (best, +21-26% over none 102.5);
none `-bs` 106 / 106; p-min 0.6 67 / 76; 0.75 62 / 68; 0.85 59 / 63; p-min 0.75 `-bs` 63 / 69. Recall 3/3 all.
`-bs` costs ~0.5 GiB more on the 5070 Ti. Do not use p-min on this build.

Tiling PARKED (arbiter): tiled and untiled graphs alternate, the scheduler re-reserves with the current small graph
and prefill reallocates every ubatch. Needs a plan-retention hook in ggml; not worth it without a measured gain.
Committed in the llama.cpp clone (env-gated, off); production stays `df22210ee`.

## Speed by depth on real context (build df22210ee, one growing conversation, 3,000 output tokens per step, no MTP)

Both PASS. Prefill = new tokens of that step (earlier ones cached). Disk cache off.

| Depth | 512K ub1024 17,25 staged: prefill / decode / free | 896K ub512 18,24 cut 393216: prefill / decode / free |
|---|---|---|
| 128K | 2630 / 60.3 / 688, 603 | 1880 / 59.7 / 472, 1709 |
| 256K | 1462 / 55.0 / 634, 571 | 910 / 54.4 / 472, 1693 |
| 384K | 991 / 50.2 / 715, 571 | 603 / 49.8 / 472, 1693 |
| 488K or 512K | 765 / 46.8 / 594, 571 (488K) | 500 / 46.0 / 467, 1693 (512K) |
| 640K | | 459 / 42.6 / 472, 1693 |
| 768K | | 457 / 39.5 / 472, 1693 |

896K stays under the 512 MiB target on the 5070 Ti (min 467; abort line 400): lower the cut-off or move one block
to the 3080 before using it daily.

MTP on the fork (`m0`, `m1`): 32K no streaming: `-bs` 106 / 108, MTP2+`-bs` 125 / 131, recall 3/3 (123 reallocation
lines in the MTP arm). 192K streaming ub1024 17,25: `-bs` 59.9 / 59.8; MTP arm ran out of VRAM on the 3080
(draft KV 384 + indexer 96 MiB in VRAM, draft compute 804 MiB) and the server exited.

`m1b` 192K streaming ub512 18,24: `-bs` 60.4 / 60.5; MTP2+`-bs` 61.7 / 61.4 (+2%), 178/242 drafts accepted, free
3080 1531 -> 1443. 1089 draft-context reallocation lines, all during prompt processing. 512K ordinary MTP (`m2`)
does not load (3080 OOM).

## M3: K/V type perplexity, all in VRAM, no streaming (df22210ee, 64K x 3 chunks, ub1024 17,25)

| K / V | PPL (+/- 0.013) | attention KV + indexer in VRAM |
|---|---|---|
| f16 / f16 | 2.3435 | 1280 + 320 MiB |
| q8_0 / q8_0 | 2.3419 | 680 + 170 MiB |
| q8_0 / q4_0 | 2.3428 | 520 + 170 MiB |

Within noise of f16. Text is the synthetic parity text repeated; quantized arms use a q8_0 indexer; native vs
fallback kernel dispatch not traced. 196K arms did not run (f16 OOM at this layout; text too short).

## Draft stream+compact (`c58ede37c`, not deployed) and MTP cycle timers

32K parity PASS in all streaming modes (0.000067, 0 reallocs).

192K streaming ub512 18,24, per 300-token reply (temporary timers): n-max 1: verify 3.98 s / 156 calls (25.5 ms per
2-token verify), catch-up 0.57 s, draft 0.57 s -> 57.5-58 t/s. n-max 2: verify 3.90 s / 121 (32 ms per 3-token
verify), catch-up 0.53 s, draft 0.79 s -> 57 t/s. Plain decode 60 t/s (16.5 ms/token). Verify dominates: each extra
token costs 7-9 ms. Draft catch-up over the 192K prompt adds ~85 s.

512K with B (draft KV 1024 + indexer 256 MiB streamed): loads. `-bs` 68 / 69 t/s, MTP2+`-bs` 63.6 / 61.0 (slower),
free 3080 2231 -> 271 MiB (below floor), draft compute 984 MiB. Recall 3/3. B fails its gates: held.

## A1 selected-row decode for quantized K/V (uncommitted in clone, `a1-test.ps1`)

32K parity PASS with switches off. q8_0/q4_0 in VRAM, f16 indexer, 196K ctx, 18,24, ub512, 172,940-token synthetic
prompt, free 1943 / 1183: mask-only decode 44-45 t/s; selected rows (`LLAMA_QSA_KV_ROWS=1`) 80.7-83.7 t/s (+85%);
prefill ~4000 both; 3/3 recall; 0 reallocations. Repeat-determinism check pending.
Repeat check (`a1-test-rep.ps1`): rows off is identical across 5 long repeats; rows ON gives different text on every
repeat (also with only 4 tokens re-evaluated). Nondeterministic: A1 NOT accepted, not deployed.

A1 after sorting the row list (clone commit, not deployed): 32K parity PASS (switches off). q8_0/q4_0 VRAM at 172K,
f16 indexer: mask-only 44.3-44.9 t/s, selected rows 78.9-82.1 t/s (+83%); 5/5 identical long outputs, 3/3 recall,
0 reallocations; free 1943 / 1168. Output differs from mask-only (different kernel). Not measured: decode-side
perplexity vs f16, native-VEC kernel trace.
