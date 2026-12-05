# Qwen4-35B-A3B UD-Q6_K: tested profiles (2026-12-05)

Each passed one near-capacity prompt (~94% fill, 3 codes returned) through `ladder/run-long.ps1`.
Measured with the desktop idle or normal (5070 Ti ~14.9-15.2 GiB free before load).
Numbers and conditions: `ladder/RESULTS.md`.

| Profile | Build | Settings | Min free MiB (5070 Ti / 3080) | Prompt / decode t/s |
|---|---|---|---|---|
| 192K f16 | official | split 18,24 | 595 / 948 | 4080 / 80 |
| 256K q8 | official | split 18,24, `-Kv q8_0 -KvV q8_0` | 449 / 1082 | 3768 / 36 |
| **256K f16, KV streaming** | qdc | split 18,24, `LLAMA_KV_STREAM=1`, `LLAMA_KV_STREAM_STAGE=1` | 1768 / 2362 | 1027 / 54 |
| 512K q8 | official | split 21,21, q8_0/q8_0, `-Ubatch 256`, `LLAMA_ARG_N_CPU_MOE=8` | 1097 / 1580 | 834 / 20 |
| **512K f16, streaming, all experts on GPU** | qdc | split 17,25, `-Ubatch 1024`, `LLAMA_KV_STREAM=1`, `LLAMA_KV_STREAM_INDEXER=1`, `LLAMA_KV_STREAM_STAGE=1` | 706 / 571 | 1247 / 45 |
| 896K f16, streaming, all experts on GPU | qdc | split 18,24, `-Ubatch 512`, as above plus `LLAMA_KV_STREAM_STAGE_MAX=393216` (clean desktop) | 943 / 1685 | 536 / 37 |
| 1M f16, streaming, all experts on GPU | qdc | split 18,24, `-Ubatch 512`, as above plus `LLAMA_KV_STREAM_STAGE_MAX=196608` | 644 / 1801 | 469 / 35 |
| 1M f16, KV streaming | qdc | split 25,17, `-Ubatch 256`, `LLAMA_ARG_N_CPU_MOE=16`, `LLAMA_KV_STREAM=1`, no staging | 3254 / 6149 | 270 / 26 |
| 1M q8 | official | split 25,17, q8_0/q8_0, `-Ubatch 256`, `LLAMA_ARG_N_CPU_MOE=25` | 2160 / 718 | 388 / 11 |

All were run with `LLAMA_ARG_FIT=off`. Decode is measured over a very short answer after the long prompt.

## Starting one (PowerShell, from `C:\ModelServe\qwen4\win`)

Run the reset line first, then exactly one block. Stop a running server with `.\stop.cmd` before switching.

```powershell
# reset (always first)
Remove-Item Env:QWEN4_BIN, Env:LLAMA_KV_STREAM, Env:LLAMA_KV_STREAM_STAGE, Env:LLAMA_KV_STREAM_STAGE_MAX, Env:LLAMA_KV_STREAM_INDEXER, Env:LLAMA_ARG_N_CPU_MOE, Env:LLAMA_ARG_MOE_CACHE_MIB, Env:LLAMA_ARG_KV_OFFLOAD -ErrorAction SilentlyContinue
$env:LLAMA_ARG_FIT = 'off'
$env:LLAMA_ARG_LOG_VERBOSITY = '4'   # as tested; logging only
```

```powershell
# 512K f16 streaming, all experts on GPU (qdc) - main long profile
$env:QWEN4_BIN = 'qdc'; $env:LLAMA_KV_STREAM = '1'; $env:LLAMA_KV_STREAM_INDEXER = '1'; $env:LLAMA_KV_STREAM_STAGE = '1'
.\start.cmd -Ctx 524288 -Split 17,25 -Ubatch 1024
```

```powershell
# 896K (5070 Ti reached 467 MiB free in the depth run: lower STAGE_MAX or move a block before daily use)
$env:QWEN4_BIN = 'qdc'; $env:LLAMA_KV_STREAM = '1'; $env:LLAMA_KV_STREAM_INDEXER = '1'; $env:LLAMA_KV_STREAM_STAGE = '1'
$env:LLAMA_KV_STREAM_STAGE_MAX = '393216'
.\start.cmd -Ctx 917504 -Split 18,24 -Ubatch 512
```

```powershell
# 192K f16, official
.\start.cmd -Ctx 196608 -Split 18,24
```

```powershell
# 256K q8, official
.\start.cmd -Ctx 262144 -Kv q8_0 -KvV q8_0 -Split 18,24
```

```powershell
# 256K f16 with KV streaming, qdc build (disk cache on)
$env:QWEN4_BIN = 'qdc'; $env:LLAMA_KV_STREAM = '1'; $env:LLAMA_KV_STREAM_STAGE = '1'
.\start.cmd -Ctx 262144 -Split 18,24
```

```powershell
# 512K q8, official
$env:LLAMA_ARG_N_CPU_MOE = '8'
.\start.cmd -Ctx 524288 -Kv q8_0 -KvV q8_0 -Ubatch 256 -Split 21,21
```

```powershell
# 1M q8, official
$env:LLAMA_ARG_N_CPU_MOE = '25'
.\start.cmd -Ctx 1048576 -Kv q8_0 -KvV q8_0 -Ubatch 256 -Split 25,17
```

LAN access: add `-Bind 0.0.0.0` with `QWEN4_API_KEY` set. `start.cmd` checks memory only before launch;
the 400 MiB abort exists only in the ladder scripts.

## Limits

- One passing prompt per profile (512K and 896K also one depth run): no stability, concurrency or quality testing.
- Streaming covers f16 attention K/V only; quantized streaming is not built. A server log line calls prefill
  staging "stage B".
- Disk cache (qdc only, on by default, prompt text in clear): saved on eviction and on clean `stop.cmd`.
- MTP works in VRAM at 32K (about +20-26% decode); it gains nothing with streaming. Vision untested.
- Older rows (256K streaming, 512K/1M q8, 1M with experts in RAM) were measured with earlier builds.
