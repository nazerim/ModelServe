# Overnight run, started 2026-12-05: coordinator tracker

**Coordinator: read this first after any break or summary. Update the status and log after every step.**
Full Opus plan with numbers: transcript of `ses_dbe2495d2ffen5ng0NhhgpXH5L`
(`opencode api get /api/session/<id>/message`). Summary below. The queue is flexible; log every change.

## Current step
All planned runs done. Profiles in `PROFILES.md`. Final verification by Qwen4 Max, then report.
No Qwen4 server is running (user: not required).

## Work packages (in order)
| WP | What | Who | Status |
|---|---|---|---|
| 0 | Preflight: parity repo/deployed, only Qwen4 running, idle VRAM | coordinator | done |
| 1 | `q4-ladder.ps1`: `-Kv -KvV -Ubatch -Ncmoe -MoeCacheMib -NoKvOffload`, `-Mode Long` (95% fill, 3 needles, `cache_prompt` false) | coder | queued |
| 2 | Official-binary ladder: R2 256K q8 `18,24`; R1 192K f16 long; R4 512K q8 ub256 ncmoe4 `20,22`; R5 1M q8 ncmoe16 `24,18`; R5b 1M q4 ncmoe7 `21,21`; R6 1M f16 KV in RAM | coordinator | R2/R1/R4/R5 done (see RESULTS); R5b/R6 not needed so far |
| 3 | Build `qdc` = b12988 + fork `disk-cache-32303`, FA kernel `q8_0-q4_0`, in `C:\ModelServe\qwen4-build`; stage `C:\ModelServe\qwen4\llama-qdc` | coordinator | built (13.4, commit a7d267c0a), staged; validation in WP5 |
| 4 | Scripts: `QWEN4_BIN=b12973\|qdc`, `-Ncmoe -MoeCacheMib -NoKvOffload -CacheDisk`; unset = unchanged argv | coder | done: `05302cb`, review PASS, suite 167/0, deployed; clean-stop open |
| 5 | Validate `qdc` (KLD < 0.001, top-1 >= 99%, greedy match, disk cache reuse after restart), rungs R4b 512K q8/q4 ncmoe2 `19,23`, R5c 1M q8/q4 ncmoe12 `23,19` | coordinator | queued |
| 6 | KV streaming port M0-M2 (zero-copy pinned host K/V; prompt staging). **f16 attention K/V only** (review). Skip if R5 speed is already >= ~70% of 192K. Stop on any parity miss | coder + coordinator | stage A coded, review PASS (2nd round), build clone commit 543a6109d; build + parity pending |
| 7 | Strata PR #7774 trial | - | dropped (user: source review only) |
| 8 | RESULTS/TODO/README, commit, restore 32K, report | coordinator | queued |

Code changes (WP1, 4, 6): coder -> `openai/gpt-6.1-terra#low` review -> test -> apply -> commit.

## Roles (one child at a time)
Plan `claude-agent/opus`; code `alibaba-token-plan/qwen3.8-flash#low` (`coder`); code review
`openai/gpt-6.1-terra#low` (`code-review`); other review/verification `alibaba-token-plan/qwen4-max`.

## Authority (user decisions 2026-12-05)
- **Target: at least 256K context**, proven with a near-capacity prompt. Higher (512K/1M) is a bonus.
- Full dev window. Local commits on `qwen4-windows` and in the build clone `C:\ModelServe\qwen4-build\src`.
- CUDA 13.5 toolkit install approved **only if** b12988 will not build with 13.4 (toolkit only, no driver).
- No push of llama.cpp branches (user reviews first). No push of this repo.
- **No Strata trial/build.** Downloading and reading its source for the llama.cpp port is fine.
- **Disk cache on** in the Qwen4 setup (dev, not production). It stores prompt text in clear.
- No need to leave a Qwen4 server running at the end (replaces the restore rule below).
- Allowed: builds under `C:\ModelServe` (only Norton-exempt tree), downloads into project folders,
  Qwen4 stop/start with VRAM monitoring, redeploying `C:\ModelServe\qwen4\win`.
- Not allowed: firewall/auth/power/reboot, deleting existing work, anything touching Qwen3.8
  (`C:\ModelServe\win`, `llama-cuda32303`, `spike\` originals).
- Keep it simple.

## KV streaming scope (user: not only f16)
Stages: A = f16 zero-copy from pinned host (parity gate); B = q8_0, then q8_0/q4_0, by passing selected rows
(`kv_rows` from `build_qsa_sel`) so CUDA reads only those; C (later) = Strata-style VRAM residency cache.
Design B after A passes and check it with `openai/gpt-6.2-sol`. The `kv_rows` route is a reviewer claim,
verify in source first. Do not treat the f16 limit of A as the end of WP6.

## Unattended decisions (user, 2026-12-05)
When a decision like the WP1 one comes up (a repeated review finding, a small extra fix, a workaround,
a reorder or drop of a step), do not wait for the user: send it to `openai/gpt-6.2-sol` (fresh read-only
`code-review`/`general` child) with the facts and the proposed action, follow its answer, and log it here.
This covers engineering judgement only. Items under "Not allowed" in Authority still need the user.
`qwen3.8-flash` may end early without a reply: check the files, then tell the same session to continue.

## Standing rules
- A context counts as working only after a near-capacity prompt passes.
- Abort below 400 MiB free on either GPU, or 10 s without telemetry.
- At the end: stopping Qwen4 is fine; state in the report what is running.
- Never print or store keys. Disk cache tests use synthetic prompts only.

## Baseline
Commit `e45a237`; `ladder/RESULTS.md` (default to 128K, `-Split 18,24` to 192K, short smoke only).

## Log
- Opus plan received.
- User decisions recorded; 256K minimum target. WP0 passed. WP3 clone/merge started.
- Qwen4 Max review (`ses_dbe1aa971ffedEuqchklswD1zO`): with quantized K/V the CUDA sparse path does NOT read selectively
  (reads all K/V per token); only f16 K/V does. WP6 restricted to f16 attention K/V (indexer q8_0 resident);
  1M f16 = 20 GiB in RAM. M3 gate also needs multi-buffer pinned alloc (4 GiB cap, silent pageable fallback);
  M2 optional (full-view copy per layer per ubatch). If official zip lacks llama-perplexity, use the qdc one for both.
- WP3: merge onto b12988 clean (build clone commit a7d267c0a); recipe in `build/`; build with 13.4 started.
- WP1 review: round 1 four HIGH, fixed; round 2: unmonitored prompt construction (repeat), lastGood reset/final sample, prompt_n+cache_n.
- User approved WP1 proposal; added unattended-decision rule (gpt-6.2-sol).
- WP3 done: qdc built with CUDA 13.4 (build 13002; web UI assets download failed, API unaffected), staged to C:\ModelServe\qwen4\llama-qdc.
- WP4 committed 05302cb and deployed; suite 167 passed 0 failed (server stopped). WP1 review round 3: two small HIGH, sent to sol.
- WP1 committed 09c64f3. Long mode verified at 32K, 192K f16, 256K q8_0 (see ladder/RESULTS.md). R4 recomputed: ncmoe 6, split 21,21.
- 512K PASS (494,414 prompt tokens, 3/3, min free 1097/1580). Attempt n6 aborted at load (correct).
- Incident: stop.ps1 refused (HALT) because Norton processes' stale parent PID matched the wrapper's conhost (PID reuse).
  Coordinator verified recorded server pid/path/start time and killed only it (`C:\ModelServe\q4-ladder\manual-stop.ps1`);
  stop.ps1 then cleared state. That attempt's answer was lost; rerun passed.
- R5 1M q8_0 ub256 ncmoe25 split 25,17 loaded (free 2171/726); long prompt running.
- KV streaming A: review HIGH (shared cuda_host race) fixed with per-device buft; re-review PASS; commit 543a6109d. Build after R5.
- Sol consult on PID-reuse stop refusal: ses_dbdd8c58affeJKU44UN0i4wr3G.
- R5 1M PASS: 991,613 prompt tokens 3/3, min free 2160/718, 388 t/s prompt, ~11 t/s decode.
- qdc vs official logits parity PASS (f16, 16K, split 18,24). Disk cache restart reuse still unverified (hard-kill stop).
- KV streaming A: parity PASS, 192K f16 3/3; staged over llama-qdc (backup llama-qdc-a7d267c0a), pin 543a6109d.
- Sol: one time-boxed M2 trial (go: 3/3, >=822 prompt t/s, >=55 decode, >=512 MiB free; then 256K f16), else keep A. M2 coder ses_dbd9237e6ffeI40FyZFIXqneeJ.
- Disk cache: eviction saves and reuse after hard restart verified (32K); shutdown save still missing.
- M2 PASS (review PASS, parity, 192K f16 3/3, 1219 t/s). qdc = 4f7b45dbf. Next: 256K f16 streaming rung.
- 256K f16 streaming PASS (1027 t/s, decode 54, free 1768/2362). Deleted own 20 GB logits scratch file.
