# Qwen4 context-ladder safety: DESIGN AND CHECKS ONLY

**Status: execution is refused unconditionally.** `ladder-safety.ps1` supports a
*future* Windows Qwen4 context ladder (65536 → 131072 → 196608 → 262144, default layout
plus two later-chosen layouts, both `pending`) with pure, fail-closed checks and a plan
builder that **retains its validated inputs for audit**. It is not a runner, and nothing
in it can become one by flipping a switch: the abort model needs an **independent
pre-resume watchdog** and a **proven exact restoration path**, neither of which is
integrated or proven today (see
[Abort/recovery policy](#abortrecovery-policy-what-a-future-runner-must-integrate)).

Additive scope: this file, `ladder-safety.ps1`, and `tests/ladder-safety-tests.ps1` only.
The three files were copied to the Qwen4 Windows running tree after review. No live
service, model file, GPU or production tree was touched by their deployment or tests.

**The ladder never manages production.** The plan's restore recipe is the Qwen4
deployment's OWN explicit serving recipe. Today's **actual Qwen4 baseline is the
authenticated wildcard bind `0.0.0.0:8001`, ctx 32768, with the API key supplied via the
`QWEN4_API_KEY` environment variable** — the restore validator accepts exactly that
(wildcard bind retained), and any non-loopback bind REQUIRES the credential **NAME** to
attest the auth. `C:\ModelServe\win` / port **8000** is refused in every recipe field of
every kind; production is not a ladder target, restore point, or concern (README
isolation contract: production is never touched, so nothing here restores it).

## What the module is

A dot-sourcing-pure library. Every check is a function over **caller-supplied data**
(recipes, expected GPU device pairs, GPU sample rows, the caller's clock and window).
It never queries the OS, never writes, never starts anything, and never calls `exit`
(test L12 audits this mechanically). Purity is what makes every refusal path
unit-testable with fake inputs — and it is also why the module can never *become* the
watchdog: a script-side monitor inside the same failure domain certifies nothing.

Function names use the `Q4Lad` prefix (zero collisions with the existing untracked
scripts); the module does not dot-source `config.ps1` (self-contained copies of the
bind/KV policies, same rules). **Every module function sets `PositionalBinding=$false`**
— all inputs named; unknown/positional calls die in the binder (tests L1c, L9).

## No free-form user text — the retention rule (review-fixed)

A user-typed label is itself a credential-shaped risk: someone can paste a key into any
"notes"/"name" field and a validator that echoes or retains it leaks it. Therefore:

* The acknowledgement is **one fixed literal**, `NO_CLIENTS_MAINTENANCE_WINDOW`. The
  former acknowledger-label parameter **no longer exists** (binder-refused, test L1c) —
  nothing user-typed identifies the acker.
* Recipe `Layout` and layout-plan `Name` fields accept **only fixed enumerated ids**:
  `default`, `pending-layout-1`, `pending-layout-2`. Recipes may use only *chosen* ids
  (`default` today; growing the enum is a deliberate module revision with its own
  tests, never a plan parameter).
* The credential field accepts **only the fixed enumerated name** `QWEN4_API_KEY`
  (absent = allowed only for loopback-only plans). NAME=VALUE shapes,
  well-shaped-but-unenumerated names, `LLAMA_API_KEY` and bare-secret strings all refuse.
* Everything else retained or printed is **pattern-locked** (IPv4, `GPU-<hex-uuid>`,
  `dddd:dd:dd.d` PCI) or **numeric**. `.Retained` contains zero free-form strings
  (test L8g asserts every retained text value equals a fixed constant).
* **Rejected or unvalidated input is never echoed** — not in refusal reasons, warnings,
  retained fields, or `Format-Q4LadderSafetyPlan` output. Canaries (identifier-shaped
  ON PURPOSE, so masking alone would not save them) are swept across ack, bind, split,
  layout, env name, device uuid and sample rows; L11a asserts they appear nowhere.

## Inputs the plan requires (all explicit, none inferred)

| Input | Rule |
|---|---|
| Maintenance ack | the exact fixed literal; missing/`BUSY`/`UNKNOWN`/wrong case/anything else → refuse. The plan cannot verify a client-free window and never infers it. |
| QWEN4 restore recipe | the deployment's own recipe to return to: today's real one — `Bind=0.0.0.0` (wildcard accepted; loopback/127.0.0.1 also valid), `Port=8001` (required), `Ctx=32768` (pow-two, 1024..262144), `Split` two parts, `KvK`/`KvV` known types (`f16` = b12973 default as shipped), `Layout='default'`. All seven required; non-loopback bind requires the attestation NAME; retained for audit once validated (L2a, L8b). |
| Ladder step recipe | same field set; `Ctx` must be **exactly one planned rung** — 65536/131072/**196608**/262144 (196608 = 3×65536 is deliberately *not* a power of two: rung membership, not pow-two, is the criterion); `Port` valid and **8000 refused**; retained once validated. |
| Credential attestation | the fixed NAME `QWEN4_API_KEY` or absent; absent is acceptable ONLY while every validated recipe binds loopback. A wildcard/LAN bind without the NAME → refusal "auth attestation missing" (L8i). A value can never be supplied at all. |
| Expected devices | exactly 2 entries, each `{Uuid, Pci}`, explicit, unique, pattern-valid. Device order/indices are never trusted: every sample must match one expected **pair** (cross-pairing aborts). Retained once validated (hardware ids are pattern-locked hex, not labels). |
| Samples + clock + window | rows `seq,unix_ms,monotonic_ms,gpu_uuid,pci_bus,free_mib,sampler_io`; explicit `NowMs` AND explicit `WindowStartMs` (missing → abort, never defaulted); `FreshWindowMs`/`MaxGapMs`/`MaxArmDelayMs` each ≥1000 and `ClockTolMs` ≥100 (defaults 5000/5000/5000/1000). |

Nothing is read from `server.state`, from live processes or from any config. A missing
recipe field is a refusal ("state-inference forbidden"), never a default.

## GPU-sample contract and verdicts

`#`/blank lines skip; every other line must parse exactly (7 fields, integer clocks,
`free` an integer 0..65536, io token in `ok|error|timeout|dead`, pattern-valid UUID/PCI).
Row content is never echoed — only structure (row numbers, field counts).

Continuity rules (a fresh LAST sample alone proves nothing):

* **Window start / fresh initial**: each device's FIRST sample must have
  `unix_ms ≥ WindowStartMs` — a stale arm covered by a recent last sample aborts.
* **Arm close (review-fixed)**: the first sample may also not arrive arbitrarily
  LATE after the window opened — `firstUnix − WindowStartMs ≤ MaxArmDelayMs`
  (default 5000 ms; exactly 5000 accepted, 5001 aborts, tested at both sides of
  the boundary). A GPU whose observation begins mid-window did not arm the gate
  at window open. Absurdly tight arm delays (<1000 ms) are themselves refused.
* **Max gap**: consecutive per-device `monotonic_ms` deltas ≤ `MaxGapMs` (default
  5000) — a frozen-then-resumed sampler is dead-sampler evidence; the gap rides the
  monotonic clock, immune to wall-clock adjustments.
* **Wall/monotonic agreement (review-fixed)**: for consecutive rows,
  `|(unix_n − unix_{n−1}) − (mono_n − mono_{n−1})| ≤ ClockTolMs` (default 1000 ms —
  ordinary NTP slew / timer granularity; exactly 1000 accepted, 1001 aborts, both
  directions). Without this, a fabricated or clock-jumped pair can show a tiny
  monotonic delta across a huge real-time outage and pass every other rule; with
  it, the disagreement fails closed (and a tolerance below 100 ms is refused as
  a config that would false-abort on normal slew).
* **Fresh last**: final sample within `FreshWindowMs` of `NowMs`.
* Per-device monotonic/seq strictly increasing, unix never backwards, nothing future,
  ≥2 samples/device; zero rows for an expected device → abort.

Threshold semantics (the exact table the operator review fixed):

| Moment | ≥512 | 400..511 | <400 |
|---|---|---|---|
| **Pre-launch arming gate** (initial sample) | requirement met | `target-miss` → **pre-launch ARMING REFUSED** (loud WARNING, never a pass, not a hard-abort) | `abort` |
| **During the window** (later samples) | fine | **WARNING** (low-water mark recorded; verdict unchanged) | `abort` |

The verdict carries `Status` (`pass|target-miss|abort`), `ArmingAllowed` (true only
when nothing aborted AND every initial ≥512), `Reasons`, `Warnings`, and per-device
measurements (samples, initial/min free, first/last unix, last seq — **measured data
only; the module holds no predictions**). A target-miss plan prints `arming: REFUSED`,
a prominent `WARNING:` block and a non-empty refusal list — it can never read as
"all checks passed" (that phrase exists nowhere in the module).

## Context order and layouts

* The ladder is exactly `65536 → 131072 → 196608 → 262144`, in order. Reordering,
  skipping, duplicating or extending (e.g. 512k) is refused; extending is a deliberate
  future module revision with its own tests.
* Layout plan: `default`(planned) + `pending-layout-1/2`(pending), fixed ids only.
  Statuses outside `planned|pending` and metric-shaped keys (`ExpectedTps`, `measured`,
  ...) refuse — **no prediction can appear as a measurement**. Refusals name the entry
  INDEX only (L6b).

## Plan retention vs. refusal (audit contract)

`New-Q4LadderSafetyPlan` keeps, in `.Retained`: the ack fixed literal, the canonical
QWEN4 restore recipe (including `bind=0.0.0.0` when attested), the canonical step
recipe, the credential NAME (enum), `AuthAttested`, the enumerated layout plan, the
ladder and the device pairs. Retention is gated by the **input validators only**: any
failed input validation (including missing auth attestation) → `.Retained = $null`. A
**GPU sample verdict failure does NOT clear Retained** — this is the intended, safe
semantics, not an inconsistency: raw samples are never part of the retained surface at
all (they appear only as per-device numeric measurements inside `.GpuVerdict`, which
carries no caller strings), so a bad verdict cannot turn validated, non-secret config
into a leak channel; the verdict's own refusals/warnings carry structure and numbers
only. Execution refusal is separate and constant: `.ExecutionAllowed` is hard-coded
`$false`; `Test-Q4LadderExecutionEnabled` is hard-coded disabled — tested for a perfect
plan, a target-miss plan, an unattested plan, a canary-swept plan and a broken plan
alike (L8d–L8l, L11a).

## Abort/recovery policy: what a future runner must integrate

`Get-Q4LadAbortPolicy` returns this as data; no item may be marked done/safe until it
is actually built and proven:

1. **independent-pre-resume-watchdog — NOT-INTEGRATED.** A monitor outside this script
   and outside the server observes the native child across the Q4Launch.exe
   suspended-create → resume window and can abort on its own. The resume-gate ordering
   proven by T26 (publication before resume, atomic job membership) is the hook such a
   watchdog would attach to; the watchdog itself does not exist.
2. **job-object-owner — NOT-INTEGRATED as an abort path.** Aborts must be delivered by
   closing the existing kill-on-close Job Object held by `serve.ps1` + `Q4Launch.exe`
   (the kernel destroys the child; no ad-hoc kills, no new kill paths).
3. **token-verified-teardown — NOT-INTEGRATED for ladder use.** Cleanup must go through
   `Invoke-Q4VerifiedTeardown` (lifecycle.ps1) under the shared mutex with a
   `run_token`-valid `server.state` (sentinel v1). No state, any ambiguity →
   blocked/refused, state preserved — the ladder inherits these rules verbatim.
4. **exact-qwen4-restoration — UNPROVEN.** After an abort or completed run the
   deployment must return to the retained authenticated `0.0.0.0:8001` (or recorded
   loopback) recipe, ctx per plan. Until the stop → restore → verify cycle is exercised
   and recorded, restoration is a human step. Production (port 8000) is never managed by
   this tree — at all, in any phase.
5. **watchdog-monitoring — NOT-INTEGRATED.** The watcher is watched: a held handle
   checked from outside the watchdog. Nothing here monitors anything, and reading a
   passing plan back as "safe to run" is the exact failure mode forbidden.
6. **abort-threshold-actuation — NOT-INTEGRATED.** The 400/512 lines here gate a *plan*
   over supplied samples; live enforcement belongs to the watchdog.

**Standing rule:** enabling execution requires new integration code, its own tests, and
a review of this document — not a parameter, not a flag, not a "one small override".

## Tests

```powershell
# native Windows (Windows PowerShell 5.1) — pure: no files, no processes, no
# compilation, no GPU, no admin, NO fixture exe anywhere (the
# C:\ModelServe\qwen4-test-scratch rule therefore cannot be violated):
powershell -NoProfile -ExecutionPolicy Bypass -File C:\ModelServe\qwen4\win\tests\ladder-safety-tests.ps1

# from WSL through the real Windows host shell (the run actually used):
"/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "$(wslpath -w qwen4/win/tests/ladder-safety-tests.ps1)"
```

Coverage: fixed-literal-only acknowledgement (label field removed, binder-checked);
the ACTUAL authenticated 0.0.0.0:8001 ctx-32768 baseline validates, is retained, and
demands NAME-only auth attestation when wildcard-bound (loopback-only plans don't);
8000 refused in every kind (production never managed); ladder ctx = exact rungs
including 196608; bind/split/KV/free-form-layout refusals; enumerated credential names;
strict ladder ordering; enumerated layout plan; canary sweep proving **no** user-typed
string is retained or echoed anywhere (refusals, warnings, Retained, formatted output);
sample arming semantics at exactly 399/400/511/512 (target-miss ⇒ arming REFUSED with
prominent warning), mid-window 400..511 warning vs <400 abort, stale-initial vs
fresh-last, arm-close boundary (first sample at exactly +5000 ms accepted, +5001 ms
aborts), huge gaps, hidden-outage clock skew (wall/monotonic disagreement beyond the
1000 ms tolerance aborts in BOTH directions; exactly-at-tolerance passes; the 60 s
wall-vs-50 ms monotonic case the old rules passed now aborts), duplicate/missing/
malformed/future/stale rows, dead-sampler io, unknown/cross-paired devices, swapped
device order; unconditional execution refusal in every plan state; binder conservatism;
abort-policy honesty; and the no-host-calls source audit.

## Limits (stated, not hidden)

* Checks over supplied samples are only as true as the caller-provided rows; the module
  cannot know whether inputs reflect reality — closing that trust gap is exactly what
  the independent watchdog must do before any run.
* The sampler that produces the rows is **not implemented**; the contract (incl.
  window/gap rules) is frozen here for its future tests.
* Ladder ceiling is 262144; 512k-class steps stay in "not tested" territory.
* Two of the three layouts are unknown by definition (`pending`): no split/KV/pin or
  per-layout disk-cache directory naming exists for them yet.
* Device UUID/PCI values are retained/printed as required by the sample contract. They
  are pattern-locked hardware ids (fixed hex), not user labels; if a policy decision
  ever treats even hardware ids as sensitive, they must move to opaque enum slots too.

## Run log

* 2026-12-04, **Windows PowerShell 5.1.26100.9818** (host), scripts executed in place
  from the WSL UNC path `\\wsl.localhost\Ubuntu-26.04\home\naz\Projects\ModelServe\...`
  via `powershell.exe -File` (wslpath-converted): **82 passed, 0 failed, 0 skipped,
  exit 0**. (First attempt failed at module parse — `$n:` read as a scope qualifier —
  and one policy-wording assertion; fixed, re-run clean.)
* 2026-12-04, same host/shell, after the second review (real 0.0.0.0:8001 authenticated
  baseline + NAME attestation; free-form labels removed → fixed enumerations only;
  canary sweeps): exact command
  `"/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "\\wsl.localhost\Ubuntu-26.04\home\naz\Projects\ModelServe\qwen4\win\tests\ladder-safety-tests.ps1"` →
  **96 passed, 0 failed, 0 skipped, exit 0**. Pure run: no files written, no processes
  spawned, no compiled executables anywhere (scratch constraint trivially honored);
  production and the live `C:\ModelServe\qwen4` untouched.
* 2026-12-04, same host/shell/command, after the third review (arm-close bound on the
  first sample after WindowStartMs with exact-boundary tests L7p–L7r; wall-vs-monotonic
  elapsed agreement within ClockTolMs, both directions, hidden-outage case L7s–L7w;
  retention documentation reconciled with the actual input-validator-only gating):
  **104 passed, 0 failed, 0 skipped, exit 0**, first attempt. Still pure - no files,
  no processes, no executables outside (because of) `C:\ModelServe\qwen4-test-scratch`.
