# Qwen4-35B-A3B UD-Q6_K: tested profiles (2026-12-05)

Each passed one near-capacity prompt (~94% fill, 3 codes returned) through `ladder/run-long.ps1`.
Measured with the desktop idle (5070 Ti ~15.1 GiB free before load); daytime use leaves less.
Numbers and conditions: `ladder/RESULTS.md`.

| Profile | Build | Settings | Min free MiB (5070 Ti / 3080) | Prompt / decode t/s |
|---|---|---|---|---|
| 192K f16 | official | split 18,24 | 595 / 948 | 4080 / 80 |
| 256K q8 | official | split 18,24, `-Kv q8_0 -KvV q8_0` | 449 / 1082 | 3768 / 36 |
| **256K f16, KV streaming** | qdc | split 18,24, `LLAMA_KV_STREAM=1`, `LLAMA_KV_STREAM_STAGE=1` | 1768 / 2362 | 1027 / 54 |
| 512K q8 | official | split 21,21, q8_0/q8_0, `-Ubatch 256`, `LLAMA_ARG_N_CPU_MOE=8` | 1097 / 1580 | 834 / 20 |
| 1M q8 | official | split 25,17, q8_0/q8_0, `-Ubatch 256`, `LLAMA_ARG_N_CPU_MOE=25` | 2160 / 718 | 388 / 11 |

All were run with `LLAMA_ARG_FIT=off`. Decode is measured over a very short answer after the long prompt.

## Starting one (PowerShell, from `C:\ModelServe\qwen4\win`)

Run the reset line first, then exactly one block. Stop a running server with `.\stop.cmd` before switching.

```powershell
# reset (always first)
Remove-Item Env:QWEN4_BIN, Env:LLAMA_KV_STREAM, Env:LLAMA_KV_STREAM_STAGE, Env:LLAMA_ARG_N_CPU_MOE, Env:LLAMA_ARG_MOE_CACHE_MIB, Env:LLAMA_ARG_KV_OFFLOAD -ErrorAction SilentlyContinue
$env:LLAMA_ARG_FIT = 'off'
$env:LLAMA_ARG_LOG_VERBOSITY = '4'   # as tested; logging only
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

- One passing prompt per profile: no stability, concurrency, quality or repeated-turn testing.
- KV streaming covers f16 attention K/V only. Not tried at 512K/1M (staging copies the whole cache per
  batch). Quantized streaming (stage B) is not built. A server log line calls the prefill staging
  "stage B"; it is stage A's M2 step.
- Disk cache (qdc only, on by default, prompt text in clear): prompts evicted from the RAM cache are
  saved and reused after restart; what is still in RAM at stop is lost.
- The mixed `q8_0`/`q4_0` cache kernel is in the qdc build but was not tested. MTP and vision untested.
