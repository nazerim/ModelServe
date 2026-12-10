# Qwen4 handover (read this first after a /compact or in a new session)

Last updated 2026-12-05 evening. Nothing is running. Details: `PROFILES.md` (start commands),
`ladder/RESULTS.md` (all measurements, chronological), `win/README.md` (deployment), `TODO.md`,
`OVERNIGHT.md` (earlier history). Run-by-run notes of 2026-12-05 are in git history.

## State
- Windows-only Qwen4-35B-A3B UD-Q6_K on RTX 5070 Ti (CUDA0, PCIe gen4 x16) + RTX 3080 (CUDA1, gen4 **x4**),
  128 GB RAM. Qwen3.8 (`C:\ModelServe\win`, `llama-cuda32303`, `spike`) is stable. **Do not touch.**
- **Installed and verified: fork build `df22210ee`** in `C:\ModelServe\qwen4\llama-qdc` (pin in
  `win/config.ps1`); deployed `qwen4\win` equals repo `qwen4/win` at the end of the run.
- llama.cpp clone `C:\ModelServe\qwen4-build\src`, branch `qwen4-kvstream`, HEAD `03a7db60b`, **ahead of the
  installed build** (see "Not installed"). `build-13.4` holds the A1 test build made just before that commit
  (embedded build-info still `c58ede37c`): rebuild before using or installing it.
- Repo branch `qwen4-windows` (public repo). Pushes are squashed; full local history on `qwen4-windows-history*`.
  `main` unchanged; `qwen4-watchdog-wip` parked, local only. `opencode.json` is deliberately untracked.
- Pushed 2026-12-05 evening (user asked): repo `qwen4-windows` (squash `9ed9f82` + this note) and the public fork
  `nazerim/llama.cpp-disk-cache` branch `qwen4-kvstream` = `03a7db60b` (includes the not-installed work).
  Unsquashed repo history: local `qwen4-windows-history-1205`.

## Usable profiles (all experts in VRAM, f16 K/V; commands in PROFILES.md)
| Profile | Near-full prompt: prefill / decode t/s | Decode by depth on real context | Min free MiB |
|---|---|---|---|
| 512K ub1024 split 17,25 | 1246 / 45 | 60@128K 55@256K 50@384K 47@488K | 1172 / 571 |
| 896K ub512 18,24, STAGE_MAX 393216 | 536 / 37 | 60 54 50 46@512K 43@640K 40@768K | 943 / 1685; **467 on 5070 Ti in the depth run** |
| 1M ub512 18,24, STAGE_MAX 196608 | 469 / 35 | not measured | 1209 / 1831 (fit, clean desktop) |
- 896K needs a lower cut-off or one block moved to the 3080 before daily use.
- Desktop: morning of 2026-12-05 (free before load ~14860 / 20230) = worst normal day; fresh reboot ~15170 / 20226.
- Targets (user): 512K minimum, ~896K practical ceiling (compacts there). Strata on the same hardware under
  Linux (Qwen3.8 Flash Next, 32K resident) ~1000/50 is a rough target only.

## What the switches do (fork)
| Env | Effect |
|---|---|
| `QWEN4_BIN=qdc` | fork build (disk cache on by default; stores prompt text in clear) |
| `LLAMA_KV_STREAM=1` | f16 attention K/V of the 10 QSA layers in pinned RAM; decode reads selected rows |
| `LLAMA_KV_STREAM_INDEXER=1` | QSA indexer master in RAM, compact pooled keys in VRAM (needs the above) |
| `LLAMA_KV_STREAM_STAGE=1` | prefill copies each layer's live K/V to VRAM per ubatch |
| `LLAMA_KV_STREAM_STAGE_MAX=N` | stage only up to N cells; reserve sized to N. 0/unset = all |
| `LLAMA_KV_STREAM_DRAFT_STAGE`, `LLAMA_QSA_TILE`, `LLAMA_QSA_KV_ROWS`, `LLAMA_QSA_INDEXER_F16` | clone only, not installed |
Scripts: `start.cmd -SpecType draft-mtp [-SpecNMax n] [-BackendSampling]` (MTP; disk cache forced off).
No resident VRAM window exists (nothing like Strata's 32K cache). No quantized streaming.

## Verification facts (do not relearn)
- Output check: `qwen4-build\parity\kld3.ps1` (32K, ub512, official base; base file ~16 GB, removed by the
  script). Pass = max KLD ~0.000067, 100% same top token, 0 `graph reallocation`. **16K is not enough.**
- Above ~33K (and in decode) CUDA sparse FlashAttention differs from dense, **stock llama.cpp too**; ubatch
  size also changes output (official ub128 vs ub512: KLD 1.18, top-1 96.9%). An exact one-cell oracle
  (`build/sparse-fa-oracle.patch`, `test-backend-ops -p sparse_oracle`) passed 12/12: numerics, not corruption.
  Judge long context by perplexity + retrieval.
- Any graph whose node count or backend order alternates (decode vs prefill) wipes the scheduler reservation
  and reallocates every ubatch. Require 0 recurring reallocations.
- Parked: sparse-FA gate relaxation (wrong output; also MSVC ICF folds the two `get_name` functions, so
  `ggml_backend_buft_is_cuda_kv_stream` is true for ordinary CUDA buffers - it is still used by `cpy.cu`,
  harmless in parity so far; fix with a real tag if touched). Query tiling (needs a plan-retention hook).

## Not installed (clone), in order of value
**A1 - selected-row decode for quantized K/V in VRAM** (`LLAMA_QSA_KV_ROWS=1` + `LLAMA_QSA_INDEXER_F16=1`,
`ladder/a1-test.ps1`). Without it the quantized path reads the whole cache per token. q8_0/q4_0 at 172K:
decode 44.5 -> 82 t/s, prefill ~4000 both, 5/5 identical outputs (rows must stay sorted: CUB top-k is
unordered), 3/3 recall, 0 reallocations, 32K parity PASS with switches off. M3 perplexity (64K, prefill path,
q8_0 indexer): f16 2.3435, q8/q8 2.3419, q8/q4 2.3428.
Required before acceptance: (1) decode-side perplexity (one token at a time, or server logprobs) <=1% vs f16,
q8/q4 <=0.5% vs q8/q8; (2) confirm native indexed VEC on both GPUs (trace/log); (3) edit/rollback/disk-restore
equals fresh; (4) near-capacity run, >=512 MiB free, 3/3; (5) deploy, launcher switches, suite, parity;
(6) **user judges q8/q4 before it becomes a profile**. Then maybe ~256-300K fully in VRAM (estimate) or MTP.
**A2** quantized streaming: not built; MMA prefill and 2-3 query verify need full-view f16 scratch.
**MTP:** 32K VRAM, official: 102.5 -> 124-129 t/s (n-max 2 + `-bs`; p-min is harmful). With streaming at
192K +2%, at 512K slower: verify costs 7-9 ms per extra token (selected rows over PCIe). Ideas: shared 8-query
sparse gather for 2-3 queries; skip duplicate catch-up pass. Draft stream+compact (`c58ede37c`) loads 512K MTP
but leaves 271 MiB on the 3080: held.
**Other:** feed compact `n_vis` straight to the lightning indexer (arbiter's next prefill bet); token embedding
(PLE) table is lazy-read, Strata locks it in RAM for 2-3% (unmeasured here).

## Untested / cosmetic
`stop -Immediate` during a real flush (fixture only); clean stop prints an empty exit code; no stability,
multi-turn or concurrency tests; vision untested; native Linux vs Windows comparison not done.

## Where things are (under `C:\ModelServe`)
`qwen4\win` deployed scripts; `qwen4\llama` official b12973; `qwen4\llama-qdc` installed fork (older copies
`llama-qdc-*`, ~3.3 GB, deletable with the user's OK); `qwen4\cache` disk cache (synthetic prompts);
`qwen4-build\` clone, `build-qdc.cmd 13.4`, `parity\*.ps1`, `tmp\` saved patches, `draft-stream` worktree
(removable); `q4-ladder\` running copies of `ladder/*.ps1` and `results\` raw logs.

## How to test and deploy
- Long prompt: `q4-ladder\run-long.ps1 -Ctx .. -Split .. -Label ..` (armed monitor, aborts < 400 MiB; exit 4 =
  invalid). Depth by context: add `-Depth` (needs `extract-context.py` output in
  `qwen4-test-scratch\depth-ctx`; delete it afterwards). MTP A/B: `mtp-test.ps1` (set `$env:QWEN4_REPO`).
- Suite: `win/tests/run-tests.ps1` (192/0 on 2026-12-05), no Qwen4 server running.
- Deploy: commit in clone, build, `kld3.ps1`, back up and copy binaries to `llama-qdc`, update the pin, copy
  `win/` and `ladder/`.
- Only `C:\ModelServe` is Norton-exempt. Use Windows git in the clone (WSL git shows CRLF noise). In
  `powershell -Command`, quote `-Split "18,24"`. PowerShell variables are case-insensitive.
- Session-history text (`opencode.db`): read-only, local server only, outside repo, never sent to cloud agents,
  mask secrets, disk cache off, delete after, report only counts and timings.

## Working agreements (user)
- `one-shot` skill (load skill id `one-shot`). One subagent per provider may run in parallel.
- Plan/design `openai/gpt-6.2-astra` or `claude-agent/opus` (one designs, a different lineage reviews/arbitrates);
  code `alibaba-token-plan/qwen3.8-flash#low`; code review `openai/gpt-6.1-terra#low` or
  `alibaba-token-plan/qwen4-max`; arbitration `openai/gpt-6.2-sol` (or opus when asked).
- Build on and optimise existing code rather than adding more; keep it simple; reviews include efficiency.
- A context "works" only after a near-capacity prompt. Correctness first, then speed.
- No global installs, reboots, Qwen3.8 changes or Strata builds without asking. Push only when asked. Public
  repos: no LAN host names, GPU UUIDs, secrets or local user paths.

## Open questions for the user
q8/q4 as a profile (after A1 checks)? Delete old `llama-qdc-*` copies and the `draft-stream` worktree?

## Strata evaluation (2026-12-06; separate tree, details outside this repo)
Upstream Strata (Windows, Qwen4 UD-Q6_K, same two GPUs) was evaluated against this fork: at 1M cold prefill/decode it
measured about 1750/69 (fp16 K/V) vs this fork's 465/36; at ~66K prefill is even. Strata also passed the same recall and
doc-QA checks, and held the 512 MiB floor with MTP and vision. Repeatability, int8 quality and persistence under a
two-GPU split are not settled; llama.cpp stays the daily driver until termbench baselines exist. Plan: finish A1
(Q8/Q8 first) and deep-prefill work here in parallel. Full notes: ~/Projects/strata/HANDOVER.md (local, not in this repo).

## Resume prompt
"Resume Qwen4 work from qwen4/HANDOVER.md: load the one-shot skill, check nothing is running, then do A1
acceptance checks (1) and (2) and report."

Update 2026-12-10: A1 passed 10/10 termbench runs at 256K but was not installed; a patched Strata build became the daily candidate. Diagnostic switches are on fork branch `qwen4-a1`.
