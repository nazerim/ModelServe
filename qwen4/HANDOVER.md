# Qwen4 handover (read this first after a /compact or in a new session)

Last updated 2026-12-05. Details: `PROFILES.md` (start commands), `ladder/RESULTS.md` (measurements),
`OVERNIGHT.md` (history of the overnight run), `TODO.md`, `win/README.md` (deployment).

## State
- Windows-only Qwen4-35B-A3B UD-Q6_K. Nothing needs to be running; the user does not require a server.
- Qwen3.8 (`C:\ModelServe\win`, `llama-cuda32303`, `C:\ModelServe\spike`) is stable. **Do not touch.**
- Repo branch `qwen4-windows` (public repo, pushed as one squashed commit; full history on local
  `qwen4-windows-history`). `main` unchanged. `qwen4-watchdog-wip` is parked, local only.
- `opencode.json` (local provider `qwen4-local`) is deliberately not tracked (`.git/info/exclude`): it names a
  LAN host. llama.cpp branch `qwen4-kvstream` is pushed to the public fork `nazerim/llama.cpp-disk-cache`.

## Where things are (Windows, under `C:\ModelServe`)
| Path | Content |
|---|---|
| `qwen4\win` | deployed scripts; keep identical to repo `qwen4/win` |
| `qwen4\llama` | official llama.cpp b12973 (default track) |
| `qwen4\llama-qdc` | fork build (`QWEN4_BIN=qdc`), commit pin in `win/config.ps1` (`4f7b45dbf`) |
| `qwen4\llama-qdc-a7d267c0a`, `qwen4\cache` | old build copy; disk cache (synthetic test prompts) |
| `qwen4-build\src` | llama.cpp clone, branch `qwen4-kvstream`: `a7d267c0a` merge of disk-cache fork onto b12988, `543a6109d` KV stream A, `4f7b45dbf` prefill staging. Local only |
| `qwen4-build\build-qdc.cmd` | build (`build-qdc.cmd 13.4`); source in repo `qwen4/build/` |
| `qwen4-build\parity\kld.ps1` | logit parity; make a base file first (`-Base`, official build; about 20 GB, delete after) |
| `q4-ladder\` | running copies of `qwen4/ladder/*.ps1`, `results\` raw logs, `manual-stop.ps1` |

## Proven (one near-capacity prompt each)
192K f16, 256K q8, 512K q8, **1M q8** (official, KV on GPU, experts partly in RAM); 256K f16 with KV
streaming + prefill staging (qdc). qdc without streaming and with streaming match official logits at 16K.

## What KV streaming is and is not
- Is: f16 attention K/V of the 10 QSA layers in pinned host RAM, one buffer type per GPU
  (`LLAMA_KV_STREAM=1`). Decode reads selected rows zero-copy. `LLAMA_KV_STREAM_STAGE=1` copies each layer's
  whole live K/V into VRAM for batches >= 32 tokens (192K: 1219 vs 411 t/s).
- Is not: **no resident VRAM window** (nothing like Strata's 32K resident), so no resident-size knob.
  No quantized K/V. Not tried at 512K/1M (the staging copy grows with the context: 2 GiB per layer pair at 1M).
- A server log calls prefill staging "stage B". In plans, stage B = quantized streaming, C = residency cache.

## Disk cache (qdc, on by default; stores prompt text in clear)
Eviction from the RAM cache writes to disk and is reused after restart (verified at 32K). The shutdown save
never runs: `stop` kills the process (`win/lifecycle.ps1`, Kill-Confirmed). Design guidance from
`gpt-6.2-sol`: `Q4Launch` gives the child no attachable console, so a stop-only patch cannot send
CTRL_BREAK. Needs an isolated console or documented process group, a separate sender, proof of recipient
scope, wait on the verified handle, existing kill as backstop; abort paths stay immediate kill.

## Quantized streaming: source facts (reviewer claims, verify before use)
CUDA reads quantized K/V selectively only with `kv_rows`; the mask-only path reads the whole cache per token.
q8_0/q8_0 VEC kernel: rows read in place for single-query decode (row list padded to 256, one list per
sequence). MMA prefill converts to full-view f16 scratch; selective conversion falls back when the list is
large. Sketch: allow q8_0 in the allocation gate (`llama-kv-cache.cpp`), have `build_qsa_sel` give I32 row
ids plus a compact mask for decode. Mixed q8_0/q4_0 kernel is compiled in qdc but never tested.

## How to test
- Ladder: `C:\ModelServe\q4-ladder\run-long.ps1 -Ctx .. -Split .. -Label ..` (Long prompt + armed backstop
  monitor; aborts below 400 MiB or 10 s without telemetry; sampled about once a second, so brief spikes can be
  missed; exit 4 = backstop ended early, run not valid). Set `QWEN4_BIN` / `LLAMA_KV_STREAM*` in the same
  PowerShell; through `powershell -Command`, quote `-Split "18,24"`.
- Scripts: `qwen4/win/tests/run-tests.ps1` (175 passed on 2026-12-05) needs no Qwen4 server running.
- After a llama.cpp rebuild: commit in the clone, rebuild, copy to `qwen4\llama-qdc`, update the pin.
- Only `C:\ModelServe` is exempt from Norton. Use Windows git in the build clone (WSL git shows CRLF noise).

## Working agreements (user)
- one-shot skill; two active agents including the coordinator.
- Plan/design `claude-agent/opus`; code `alibaba-token-plan/qwen3.8-flash#low` (may end early: check files,
  tell the same session to continue); code review `openai/gpt-6.1-terra#low`; judgement calls
  `openai/gpt-6.2-sol`; other review/verification `alibaba-token-plan/qwen4-max`.
- Keep it simple; no edge-case frameworks. A context "works" only after a near-capacity prompt.
- Dev window for Qwen4. No global installs without asking (CUDA 13.4 is enough). No Strata build (source
  reading is fine). Ask before pushing llama.cpp branches. Never print keys.

## Open work (user request 2026-12-05, in order)
1. 1M with f16 streaming? Resident KV window (e.g. 32K, then larger; tune free VRAM vs speed): not built.
2. Clean stop so the disk-cache shutdown save runs.
3. Compressed-cache streaming (q8_0/q8_0, then q8_0/q4_0).
