# Production profiles: q5 and q4 (native Windows)

Measured 2026-11-29. Hardware: RTX 5070 Ti (CUDA0, desktop) + RTX 3080 20 GB (CUDA1).
Build: llama-server `disk-cache-32303` (3d7f30d9b) with the `q8_0-q4_0` FlashAttention kernel.

**Startup status: tested 2026-11-29** with `start.cmd` (q5) and `start.cmd q4`: start, ~150k prompt, `stop.cmd`, no leftover processes, restart, disk cache reuse. Power limits during all tests: 3080 220 W, 5070 Ti 275 W.

## Profiles

Common: ctx 262144, draft KV q8_0, MTP draft (depth 2), mmproj F16 on the 3080, image tokens 1024 to 2048, mtmd batch cap 1024, `--cache-ram 32768`, model name `qwen3.8-27b`, bind `0.0.0.0` with API key.

| | q5 (default) | q4 |
|---|---|---|
| Model | UD-Q5_K_M | UD-Q4_K_XL |
| Split (5070 Ti, 3080) | 31,35 | 32,34 |
| `-ot` | `blk.64.*=CUDA1,blk.32.*=CUDA0` | `blk.64.*=CUDA1` |
| KV K/V | q8_0 / q8_0 | q8_0 / q8_0 |
| Batch / ubatch | 8192 / 256 | 8192 / 512 |

Commands: `start.cmd` or `start.cmd q5`, `start.cmd q4`, `stop.cmd`. Ready in about 16 s (q5, warm file cache).

- Called from WSL, `start.cmd` does not return until the server stops (WSL keeps the output pipe open). Run it in the background and poll `/health`.
- `stop.cmd` stops only the server that `start.cmd` started. Stop a foreground `serve.cmd` with Ctrl-C. `stop.cmd -Force` kills at once and loses the unsaved cache.

## Memory limit

Target: at least 512 MiB free on each GPU. A short dip below 512 on the 3080 is not always a failure, but report it. The benchmark scripts stop a run below 400 MiB.

## Fallback if memory is short: KV q8_0 / q4_0

Change the V type only. The layout and batch stay the same:

- **q4:** `start.cmd q4 -KvV q4_0`
- **q5:** `start.cmd q5 -KvV q4_0`

This saves about 1 GiB on each GPU. The q5 fallback has the same speed as q5 (see the speed table).

Tested alternative for q5 (speed measured, less free memory on the 5070 Ti):
`start.cmd q5 -KvV q4_0 -Split 32,34 -OvTensor blk.64.*=CUDA1 -Ubatch 512`

The three commands resolve correctly with `start.cmd ... -WhatIf`. No real boot through `start.cmd` yet (the same settings were booted by the benchmark script). Each layout, KV type and `-OvTensor` pin needs its own disk cache directory.

## Measured results

Lowest sampled free VRAM in MiB, 5070 Ti / 3080. Sampling is about 1 s, so short peaks can be missed. Free VRAM also changes with desktop use.

| Setup | ~150k text | ~250k text + 4096 output | ~250k text + one 3072x2048 image (max 2048) |
|---|---|---|---|
| q4 | 1539 / 2010 | 1539 / 2010 | 1537 / 1794 |
| q4 fallback | 2563 / 3034 | 2563 / 3034 | 2561 / 2818 |
| q5 | 1099 / 868 | 1099 / 868 (max 1024 boot) | **859 / 654** |
| q5 fallback (31,35) | 1816 / 1904 | text part: 1760 / 1904 | 1760 / 1806 |
| q5 alternative (32,34, ubatch 512) | 1399 / 2088 | 1399 / 2088 | 1397 / 1874 |

q5 text runs used image max 1024. At max 2048 the 3080 had about 140 MiB less free.

Speed at ~150k input, mean of 3 prompts, MTP on (tokens/s):

| Setup | Prompt | Decode |
|---|---|---|
| q4 | 999 | ~35 |
| q4 fallback | 998 | 34 |
| q5 | 874 | 32 |
| q5 fallback (31,35) | 872 | 31.5 |
| q5 alternative (32,34, ubatch 512) | 979 | 33 |

- At ~250k, a new prompt takes about 5.5 to 6.5 minutes before output starts.
- MTP: decode is about 1.7 to 1.8 times faster, prompt processing is about 15% slower, and it uses about 2 GiB more on the 3080. `-Spec none` is the other fallback for memory (not tested with all profiles). For a new prompt, MTP wins above about 1100 output tokens at 150k and 1600 at 250k (estimates).

The q5 layout (31,35 plus the block 32 pin) costs about 11% prompt speed against 32,34, with either KV type. It is used because q8_0/q8_0 does not fit at 32,34.

## 3080 power limit: 220 / 250 / 300 W

**Chosen for daily use (2026-11-29): 220 W** on the 3080 and 275 W on the 5070 Ti. The boot task applies these. 250 and 300 W are measured options, below.

q5 and q4 (default KV), the same three ~150k prompts at each limit, 5070 Ti at 275 W. Prompts, output length matched run for run.

| 3080 limit | q5 prompt / decode (t/s) | q4 prompt / decode (t/s) | ~150k prompt time q5 / q4 |
|---|---|---|---|
| 220 W | 874 / 32.0 | 999 / 34.8 | 172 s / 150 s |
| 250 W | 928 / 32.5 | 1061 / 35.2 | 162 s / 141 s |
| 300 W | 979 / 32.7 | 1131 / 35.5 | 153 s / 133 s |

300 W against 220 W: prompt +12 to +13%, decode about +2%.

**The decode difference is uncertain.** Each power limit ran as its own block, not interleaved. Warm-up or other changes over time can cause a difference of 1-2%. All six matched runs were a little faster at the higher limit, but this does not rule that out. The prompt gain is better supported: it is larger, and between 250 and 300 W the 3080 clock rose with it.

3080 telemetry, about one sample per 0.9 s (220 W was not sampled this way):

| | 250 W prefill | 300 W prefill | 250 W decode | 300 W decode |
|---|---|---|---|---|
| mean SM clock (MHz), q5 / q4 | 1586 / 1548 | 1700 / 1665 | 1625 / 1656 | 1767 / 1778 |
| mean power (W) | 243-245 | 289-291 | 227-228 | 260 |
| mean / max temp (C) | 74-77 / 80 | 78-80 / 82 | 77 / 78 | 78-79 / 80 |
| GPU busy | ~95% | ~95% | 60-63% | 60-62% |

- At 300 W no 3080 prefill sample was below 1575 MHz. At 250 W the lowest was 1335 MHz.
- The software power cap was active in all phase samples of the 3080. No software or hardware thermal slowdown flag was seen.
- Temperature reached about 81-82 C by the end of each 300 W prefill (2 to 2.5 min). The card's target is 83 C (max operating 93, slowdown 95). Longer load or a warmer room can reach the target.
- No GPU or power events in the Windows System log.
- 3080 fan speed always reads 0%, also at 82 C: treat it as not reported. Memory temperature is not reported.
- These are short tests. They do not prove long-term stability. The owner reports that the current 20 GB 3080 and new RAM / board setup are very stable. The old reset history is from the earlier 32 GB RAM / 10 GB 3080 setup.

## Disk cache

Tested with ~150k tokens:

| | q5 | q4 |
|---|---|---|
| First request | 172 s | 152 s |
| Same prompt after restart | 10.2 s | 9.3 s |
| Tokens reused | 149,987 | 149,987 |

- The first 64 output tokens were the same before and after the restart.
- The cache file is written at shutdown (about 5.8 GiB for 150k tokens). `stop.cmd` took about 10 s.
- Each saved state is a new file. Each directory is capped at 64 GiB, and each profile or setting has its own directory under `C:\ModelServe\cache`. The total can grow past 64 GiB.
- Directory name: `<profile>-<ctx>-s<split>-<batch>x<ubatch>-<kv>[v<kvV>][-pin<hash>]`. Examples: `q5-262144-s31x35-8192x256-q80-pin0a50f4e0` (q5 default), `q4-262144-s32x34-8192x512-q80-pin43887b2c` (q4), `q5-262144-s31x35-8192x256-q80vq40-pin0a50f4e0` (q5 with `-KvV q4_0`). The `pin` part is the first 8 hex digits of the SHA-256 of the `-OvTensor` string, so two pins give two directories.
- The q5 and q4 directories from before the pin part was added are not used any more. Their names have no `-pin`.
- Old directories (`q3-*`, `q4s-*`, `q4-1*`) belong to retired setups. Nothing uses them.
- Cache files hold prompt text in clear.

## Not tested

- Disk cache at ~250k, disk cache with images, and loss behaviour after a crash.
- Access from a second LAN device (the LAN address was only tested from this PC).
- More than one image per request, many turns near full context, q8_0 mmproj, 512k context.
- Image max is not a strict limit: rounding can go slightly over it.
- Small print in large images is often read wrong, also at 2048.
- Quality: the benchmark could not tell the quants or KV types apart. This does not show that they are equal.

## Findings from older tests

From 2026-09-24: 10 GB 3080, q3 profiles, older llama.cpp builds. **Not retested on the current setup** unless noted.

- **Draft placement:** `--spec-draft-device` (`-devd`) did not move the MTP draft that is inside the model file. In the current source, the draft device list still applies only to a separate draft model, and the draft KV type (`-ctkd` / `-ctvd`) applies in both cases (code read only, 2026-11-29). `-ot` can move the weights of the draft block.
- **Draft depth:** keep 2. At depth 7, prose decode was 34% slower than at depth 2, because the draft steps run one after another. This was a single probe run. Depth 3 and 4 were not measured there or in the current benchmarks.
- **Separate draft model:** it may allow the whole draft to be put on one GPU. This was only an idea. Not tested.
- **Benchmark traps:** a repeated prompt with the prompt cache on is loaded, not computed, so its speed is not a real prompt speed. Always state the cache state. Test order and GPU warm-up can look like a real effect: interleave the setups and repeat them. (The current long-prompt benchmarks ran with prompt cache reuse off and shuffled the setup order in each round. The power comparison did not interleave.)
- **If free VRAM is unexpectedly low:** look for other GPU users. In September, Norton `model_host.exe` held about 450 MiB on the 3080. On 2026-11-29 the idle 3080 showed about 11 MiB used.

## Rules

- Start the server with `start.cmd`. If you run `serve.ps1` by hand, use `powershell -File`, not `-Command` (`-Command` dropped `--cache-ram`).
- Plain HTTP: keep port 8000 on the local network only. Do not forward it on the router.

Raw results: `C:\ModelServe\logs\w8-bench-*.csv` and `w8-image-*.csv`.
