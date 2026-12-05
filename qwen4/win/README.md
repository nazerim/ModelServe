# Qwen4 isolated Windows server (`C:\ModelServe\qwen4`)

Test deployment for **Qwen4-35B-A3B** (MoE, ~35B total / ~3B active) on native Windows,
fully separated from the production Qwen3.8 server (`C:\ModelServe\win`, port 8000).
Source of these scripts: repo `qwen4/win/`; the running copy is deployed to
`C:\ModelServe\qwen4\win` by `install.cmd`.

**Status: lifecycle implemented and fixture-validated on the Windows host; NOT yet booted
against a real GPU or the real `llama-server.exe`.** The behavioural suite (139 cases) has
run on Windows PowerShell 5.1, including REAL spawned start→serve→Q4Launch→fixture chains
(launch/stop concurrency, abandoned mutex, state corruption, wrapper-crash job-kill, PID
identity). No real server, GPU, or model file was touched. Run `tests\run-tests.ps1` and
`check.cmd` on the Windows host before the first real `start.cmd`, and treat every runtime
number below as an initial value to measure.

## Layout

| Path | Content |
|---|---|
| `C:\ModelServe\qwen4\win\` | running copy of these scripts (+ `tests\`, + `Q4Launch.exe` compiled from `Q4Launch.cs`) |
| `C:\ModelServe\qwen4\llama\` | pinned official b12973 win-cuda-13.5 binaries (always the `install.cmd` target) |
| `C:\ModelServe\qwen4\llama-qdc\` | optional `qdc` track: b12988 + fork `disk-cache-32303` (commit `4f7b45dbf`, includes KV streaming stage A and prefill staging), staged by hand from `C:\ModelServe\qwen4-build` (`qwen4\build\build-qdc.cmd`) |
| `C:\ModelServe\qwen4\cache\<config-id>\` | per-configuration disk prompt-cache dirs (created at first `qdc` boot; **holds prompt text in clear**) |
| `C:\ModelServe\qwen4\models\` | the two UD-Q6_K shards (flattened) |
| `C:\ModelServe\qwen4\dl\` | downloaded zips (kept, hash-verified) |
| `C:\ModelServe\qwen4\logs\` | `server.out/err.log` (NATIVE server, via Q4Launch), `wrapper.out/err.log` (serve.ps1), rotated, keep 5 |
| `C:\ModelServe\qwen4\server.pid` / `server.state` | identity of THIS deployment only (state: sentinel v1 schema, atomic writes) |
| `C:\ModelServe\qwen4\models.verified.txt` | SHA-256 stamp written by `-VerifyModels` |

## Isolation contract (what the scripts enforce, not just promise)

- **Root**: fixed canonical `C:\ModelServe\qwen4`. `QWEN4_ROOT` exists ONLY for the test
  harness (`QWEN4_TESTS_RUNNING=1`); a real boot with any override is refused. The path is
  canonicalized (`GetFullPath`) BEFORE any comparison, so `..`, mixed separators and 8.3
  decorations cannot pose as isolated; a root equal to `C:\ModelServe` or inside any
  production component (`win|models|logs|llama*|cache|dl|spike` - anything other than
  `qwen4`) is refused. A **junction/symlink guard** covers not just directories but EVERY
  managed path - model shards, the `models.verified.txt` stamp, `server.state`/`server.pid`,
  the exe, cached archives, and log rotation targets (`Assert-Q4TreeSafe`, run at config
  load, again before first write, and again in install after creating dirs): any reparse
  point or unreadable component along those chains aborts before bytes are touched -
  textual isolation alone was exactly what the review rejected. Production
  (`win/`, `models/`, `cache/`, `logs/`, `server.pid/.state`) is never read, written,
  stopped or "repaired" by anything in this tree - and nothing here restores production
  either: production is simply never touched. The model directory is populated by a
  separate, independent download process; these scripts verify files there but never
  modify that directory's contents or placement.
- **Port 8001**, bind **127.0.0.1** by default. `wsl|lan|all|0.0.0.0` binds are refused; a
  literal IPv4 is the deliberate opt-in path. Port **8000 is refused outright**: the
  production port can never be occupied by accident.
- **No arbitrary passthrough**: `serve.ps1`/`start.ps1` have NO `ExtraArgs`, no
  `-ModelDir`, no `-Bin`. Unknown switches die in the parameter binder; every named value
  passes an allowlist (`Get-Q4ValueRefusal`: int ranges; strict charsets for Ngl/Split/
  OvTensor/Alias/Kv - no leading dashes, no `--`, no flag-shaped values), so an argument
  cannot smuggle a flag, secret or newline into argv, and the verified model path IS the
  exec path. `-Bind` is fully resolved by the SHARED resolver in `start.ps1` BEFORE any
  launch (invalid binds never reach `Start-Process`), every forwarded element is asserted
  quote/control-free (Start-Process joins WITHOUT quoting), and `serve` revalidates the
  whole set at its own boundary.
- **Own API-key variable** `QWEN4_API_KEY`. The production `LLAMA_API_KEY` is *removed from
  the child environment* unless this tree's own key supplies it, so no production secret
  leaks in by inheritance. The key is never in argv (asserted before exec) and never printed.
- **Own start mutex** (`Global\ModelServe-Qwen4-start`) shared by start, stop, serve's
  native-launch section, install AND check: every lifecycle decision samples state and
  process inventories UNDER the lock (never a pre-lock snapshot). An
  `AbandonedMutexException` (previous holder died) means the lock IS owned: it is flagged
  and recovered conservatively - start refuses to clear any state or boot under a
  suspicious lock, install refuses outright, stop proceeds only through the verified
  teardown - and the lock is ALWAYS released. The readiness poll runs unlocked, but every
  post-poll action re-acquires the mutex, reloads the state, and proceeds only while it
  still identifies THIS exact launch (same `run_token`, same wrapper PID + creation time);
  when a newer run has taken over, its state and processes are NOT touched.
- **Strict inventories, never inferred absence**: every process scan is a strict CIM
  query - a failed/unreadable query is AMBIGUOUS and refuses the decision (start gate,
  stop, cleanup, install), it is never read as "no processes". Per-process identity is
  tri-state too: `gone` (provably absent) is distinct from `unreadable` (access denied,
  WMI failure), and only `gone` may satisfy a "nothing remains" conclusion.
- **State file: sentinel + strict schema + atomic writes**: `server.state` carries the
  `# qwen4 server.state v1` sentinel, a fixed validated key set (PID/creation-ticks
  pairing, 32-hex run token, port range), and is written tmp-file + atomic replace.
  Corrupt, legacy (pre-sentinel) or unreadable state is NEVER overwritten or deleted by
  any script - start/stop/install refuse and preserve it for deliberate manual resolution.
- **Native PID published BEFORE the process runs**: `serve.ps1` launches the server
  through `Q4Launch.exe` (compiled on demand from `Q4Launch.cs` beside the scripts,
  hash-marked, in-box csc - no downloads). The helper creates the native process
  SUSPENDED and assigns it to a kill-on-close Job Object **atomically at creation**
  (`STARTUPINFOEX` + `PROC_THREAD_ATTRIBUTE_JOB_LIST`, Windows 10+/Server 2016+), so the
  child is in the job from the instant it exists - there is NO post-creation assignment
  gap in which a helper crash could leave a suspended orphan (proven by a forced crash at
  that exact boundary, T26g; on older Windows CreateProcess fails and no child is created).
  It reads PID + creation time from the real process handle and publishes them atomically;
  serve records that identity in `server.state` UNDER the shared mutex and only then sets
  the named resume event.
  The helper creates the resume event BEFORE writing the publication, so "pub exists =>
  event exists" is an invariant - the opener can never race event creation (proven under
  an intentionally delayed publication window, T26e).
  There is no window in which a running native server is unrecorded - the old
  launch/stop race (native PID published only after the health poll) is gone. If the
  wrapper dies at any point, the helper closes the job and the KERNEL kills the child;
  if the helper itself dies, its job handle closes with the same result. No orphans,
  no inferred killing. Handle inheritance is explicit at BOTH spawns: start launches the
  wrapper with `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` (only its two logs + NUL stdin), and
  the helper clears inheritance on its own std handles before creating the native child,
  so a capturing parent's pipe is never inherited by a long-lived descendant (which would
  hang the caller after start exits - measured and fixed). argv is quoted with MSVCRT
  rules; child stdout/stderr append to `server.out/err.log` (the wrapper's own output goes
  to `wrapper.out/err.log`). No secret ever enters the spec or argv.
- **Refuses to co-exist at start**: any `llama-server.exe` process (production included)
  or any listener on the target port aborts the start before anything is written or
  launched; serve re-checks under the lock immediately before the native create,
  excluding only its OWN recorded launch (self). Port discovery is STRICT: a missing
  `Get-NetTCPConnection` or a query that FAILS for ANY reason (any error category,
  including `ObjectNotFound`) is UNREADABLE and refuses (never "free"). The only proof
  of "free" is a SUCCESSFUL snapshot of ALL listeners (`-State Listen`, never filtered
  by port) with no row for the port after local filtering - a port-filtered query that
  matches nothing throws the SAME `ObjectNotFound` category as a broken/missing cmdlet
  (measured on this box 2026-12-04: no-match `CmdletizationQuery_NotFound` vs
  `CommandNotFoundException`), so no error is ever read as free; a machine with zero
  listeners reads UNREADABLE, by design. Readiness and check handle an
  unreadable port conservatively (NOT READY / UNREADABLE); stop's port verification is
  argv-based via the unified teardown, not a listener query. Refusals print PIDs and image
  paths **only** - foreign command lines are never echoed, because they can contain anything.
- **Never kills anything it cannot prove**: `stop` REQUIRES a schema-valid `server.state`,
  reads it (and the strict inventories) only under the shared mutex, and runs the SAME
  unified fail-closed teardown (`Invoke-Q4VerifiedTeardown`, lifecycle.ps1) that start's
  failure cleanup uses. A kill needs ALL of: recorded PID + creation time still matching
  (handle-anchored, so PID reuse cannot retarget it), image under this root, serving argv
  on the recorded port with this model dir, AND proven parentage to the recorded wrapper
  (the walk crosses Q4Launch.exe; any unreadable step is ambiguous, not "no"). If the
  RECORDED SERVER fails live re-verification, stop REFUSES as a whole: the wrapper is not
  killed, no success is claimed, state stays. Unrecorded serving/suspect processes under
  the root block the wrapper kill too - orphaning is never "stopped". Every kill is
  confirmed by a waited exit; the final strict scan must prove nothing of this tree
  remains before state is removed. Ambiguity at any step => refusal or blocked, state
  preserved, never a guess. In the own-descendant kill pass a LIVE pid whose creation time
  differs from its scan row - only when BOTH times are readable and non-zero - PROVES the
  scanned child exited and Windows reused its PID (typical after the graceful flush frees
  the helper/wrapper/conhost PIDs): the new owner is NOT signalled and the old child counts
  as gone - no false block (real-host finding 2026-12-05; fixtures T40a/b). An UNREADABLE
  handle or scan time stays AMBIGUOUS: nothing signalled, BLOCKED, state preserved. The
  final strict scan still blocks if anything of this tree provably or
  ambiguously remains under the same lock. With NO state, "not running" is claimed only when the tree is
  provably empty: own processes under the root AND llama-servers with an unreadable path
  or argv (unattributable - a possible server of this tree) all REFUSE; only a readable
  image path outside the root proves a process foreign (`Get-Q4LlamaAttribution`).
- **Launch ownership**: a REAL `llama-server` boot is possible only through `start.cmd`.
  `start` records the actual launch relationship in `server.state` before/at spawn:
  `run_token` (per-launch nonce), `serve_pid`/`serve_ticks` = the CHILD's own PID and
  creation time (the very process that runs `serve.ps1`, taken from the spawn handle -
  no CIM fallback), and `owner_pid`/`owner_ticks` = start's own identity. On a real boot
  `serve.ps1` verifies ALL of: correct nonce, recorded `serve_pid` equals its own `$PID`,
  recorded ticks equal its own creation ticks, its live CIM parent equals `owner_pid`,
  AND the owner is still alive with its recorded ticks (a start that died cannot leave
  an unowned boot). A direct `serve.cmd` boot fails the token leg; a copied token fails
  the self-PID/parent legs. Proven end to end by real spawned chain tests (T16, T27).
  There is no bypass switch.
- **Fail-closed VRAM gate**: every GPU must report >= 512 MiB free; a reading is trusted
  only when nvidia-smi exits 0, every row parses as an integer, and the GPU count equals
  the expected 2. No answer, a partial or malformed reading, or a wrong count all abort
  the start. `-SkipGpuCheck` is the loud, explicit override.
- **Fail-closed telemetry**: any `GGML_KQNET_PUBLIC_TOKEN` in Process/User/Machine scope
  aborts the boot (names reported, values never); the child always gets
  `GGML_NO_TELEMETRY=1`. (b12973 has no telemetry code in `common/` - the guard exists for
  any future binary swap.)
- **Disk prompt cache: none on the default track**: with `QWEN4_BIN` unset/`b12973` no cache
  flags are sent; there is nothing to flush, which is why `stop` is a verified hard-kill
  (no flush line). In-flight requests are lost; stated, not hidden. The `qdc` track adds a
  bounded graceful `CTRL_BREAK` flush before the same kill backstop - see "Binary tracks".
- **No firewall rules, no scheduled tasks, no power settings** - no switches for them at
  all. (Production's power-limit boot task keeps running untouched; this deployment neither
  depends on it nor changes it.)
- **Installer/check share the same lock**: a real `install.cmd` holds the start/stop mutex
  for the whole run (preflight and per-file plans BEFORE any transfer byte), refuses while
  a boot is recorded live or its identity is unreadable, refuses over corrupt state, and
  refuses an abandoned lock conservatively. `-DryRun` is read-only and lock-free.
  `check.cmd` samples state/coexistence under a short lock hold and reports UNVERIFIED
  (never guesses) when the lock is held or an inventory is unreadable.
- **Compiler temp/executable placement**: only `C:\ModelServe` is Norton-scan-exempt on
  this box, so no compiled executable or compiler temp file may land in Windows TEMP
  outside it. The test suite sets `TEMP`/`TMP` process-wide to a unique directory under
  `C:\ModelServe\qwen4-test-scratch` (every child compiler/test process inherits it), and
  all compiled fixtures land under the fixture root. Production compiles (`Add-Type` in
  `start.ps1`, `csc` in `Install-Q4Helper`) run inside `Invoke-Q4CompileScoped`, which
  scopes `TEMP`/`TMP` to a unique dir under the deployment root and restores it after -
  children are spawned outside the scope, so the server's own TEMP is unchanged. T32
  verifies the placement (harness + child `GetTempPath`, watcher-confined compiler output,
  scope-and-restore).
- **Inheritance check**: the only things reused from production are *lessons* (the native
  stderr trap, curl-bounded health polls, argv-identity for serving processes, PIN-style
  assertions, and PS 5.1's `exit`-in-dot-source quirk - hence the explicit
  `Initialize-Q4Deployment` call after every dot-source). Nothing dot-sources
  `win/config.ps1`.

## Pinned versions (verified against upstream APIs on 2026-12-04)

### llama.cpp official `b12973`

Tag commit `59b716523f1ba73be12a9f0f51eb4c072b7fa523`, published 2026-12-03.
**Note: upstream marks this release as PRE-RELEASE** (first build with Qwen4 support at
the time of writing). If a later full release supersedes it, re-pin deliberately.

| Asset (win-cuda-13.5-x64) | Size (bytes) | SHA-256 |
|---|---|---|
| `llama-b12973-bin-win-cuda-13.5-x64.zip` | 234,761,071 | `dc5f735d0804ce17ceae5bca3cf6becb22f165df28620ed6f343432ea2f67226` |
| `cudart-llama-bin-win-cuda-13.5-x64.zip` | 426,314,199 | `c2bf4cc202bfbaaa7a0b75f5082457c3811326947bb216059b72839d844e9cba` |

Windows CUDA track moved **13.4 → 13.5** since the production pin (b11034): the driver must
support the CUDA 13.x runtime shipped in the cudart zip. `install.ps1` verifies size AND
SHA-256 before extracting; `check.cmd`/`serve.ps1` then verify the binary reports `12973`.

### Model: `unsloth/Qwen4-35B-A3B-GGUF`, `UD-Q6_K` (2 shards)

| File (flattened into `qwen4\models\`) | Size (bytes) | SHA-256 (HF LFS oid) |
|---|---|---|
| `Qwen4-35B-A3B-UD-Q6_K-00001-of-00002.gguf` | 29,186,981,984 | `51a62faf719e54096d462a20aa7cb8061213bc5a875c6ba59697461ad3cf52f4` |
| `Qwen4-35B-A3B-UD-Q6_K-00002-of-00002.gguf` | 21,760,487,616 | `537fac733dd303202d4d13e517fd27eb0726b4e6452a45ae6540fa5db067ba0e` |

Total **47.45 GiB** of weights vs **36 GiB** combined VRAM: this deployment cannot be a
"fit it all on GPU" profile. Hence lazy mmap (`--load-mode mmap`), 1 slot, low ctx, MTP off.
Reserve ~55 GiB free on the system drive for download + margin.

## Setup

```bat
:: one-time, from the repo checkout (or \\wsl.localhost path):
C:\...\qwen4\win\install.cmd -DryRun         :: print every action first
C:\...\qwen4\win\install.cmd                 :: scripts + binaries (models: instructions only)
```

### Model shards — manual verified download (default path)

`install.cmd -Models shards` will fetch them with resume + hash check, but 47.4 GiB is
usually better done with your own tooling. Either way the files must end up named exactly
as the table above in `C:\ModelServe\qwen4\models\`, and must pass a full SHA-256 pass:

```bat
curl.exe -fL -C - -o C:\ModelServe\qwen4\models\Qwen4-35B-A3B-UD-Q6_K-00001-of-00002.gguf ^
  "https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/main/UD-Q6_K/Qwen4-35B-A3B-UD-Q6_K-00001-of-00002.gguf"
curl.exe -fL -C - -o C:\ModelServe\qwen4\models\Qwen4-35B-A3B-UD-Q6_K-00002-of-00002.gguf ^
  "https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/main/UD-Q6_K/Qwen4-35B-A3B-UD-Q6_K-00002-of-00002.gguf"

:: then the no-blind-promotion step (computes SHA-256, compares to the manifest, writes the stamp):
C:\ModelServe\qwen4\win\install.cmd -VerifyModels
```

A file with the right name and size but no stamp is refused by `serve`/`start`; a file whose
size or mtime drifts after stamping is refused as `stale:` — re-run `-VerifyModels`.
Partial downloads are accounted, not clobbered: `install.cmd` plans each file
absent/resume/complete/oversize, charges the free-space check only the REMAINING bytes
(a 75% shard counts 25%), and resumes with `curl -C -`. An OVERSIZE shard (local bytes >
manifest) is REFUSED with recovery instructions - never resumed, and never deleted either:
these scripts do not remove anything from `models\`; a file there may belong to the
independent download process. Every oversize plan is refused BEFORE any shard transfer
starts (T21: the absent-but-downloadable first file is left untouched when the second is
oversized). Deploy destinations (the `win\` and `win\tests\` directories and every copied
leaf-file path) are junction-guarded before the first byte is copied, and the copy is
file-only over exactly the guarded set. Before ANY extraction, every entry of the staged
zips is enumerated: traversal (`../`), absolute (`C:/`, leading slash), and NTFS-stream
entry names are refused, and every extract target (all DLL leaves included) is checked
against existing reparse points along its chain and at the leaf - nothing expands until
the whole entry list is safe (T22).

## Daily use

```bat
C:\ModelServe\qwen4\win\check.cmd              :: read-only preflight
C:\ModelServe\qwen4\win\start.cmd -DryRun      :: all gates + resolved command, starts nothing
C:\ModelServe\qwen4\win\start.cmd              :: boot, poll /health, record identity
C:\ModelServe\qwen4\win\stop.cmd               :: verified stop (see caveats)
C:\ModelServe\qwen4\win\serve.cmd -DryRun      :: argument assembly only (real boots REFUSED, exit 5)
```

Client URL: `http://127.0.0.1:8001/v1`, model id `qwen4-35b-a3b`.
Environment overrides use `QWEN4_*` names only (`QWEN4_CTX`, `QWEN4_PORT`, `QWEN4_BIND`,
`QWEN4_MODEL_DIR`, `QWEN4_NGL`, `QWEN4_SPLIT`, `QWEN4_OVTENSOR`, `QWEN4_API_KEY`,
`QWEN4_BIN`, `QWEN4_ROOT`): generic names exported for the production server can never move
this deployment's defaults.
**WSL clients cannot reach a 127.0.0.1 bind** — that is by design here; if a client must run
in WSL, decide explicitly and boot `-Bind <literal-host-ip>` plus `QWEN4_API_KEY` (and open
your own firewall rule; nothing in this tree will).

`start.cmd` refuses while production runs (the 512 MiB/GPU gate would usually fail anyway
while q5/q4 holds the cards). Stop production manually if you want to dedicate the GPUs to
Qwen4 experiments — this tree will never do it for you, and production needs no restoration
afterward because it was never touched.

## Binary tracks: `b12973` (default) and `qdc` (disk prompt cache)

`QWEN4_BIN` selects which `llama-server.exe` this deployment boots. Exactly three values
are accepted; anything else is refused by every script (config `Initialize`, exit 2, nothing
launched/read/written):

| `QWEN4_BIN` | Exe | Behaviour |
|---|---|---|
| unset / `''` / `b12973` | `C:\ModelServe\qwen4\llama\llama-server.exe` | today's exact contract: pinned official build, **no** `--cache-disk` flags, record `BIN=fixed DISK=off` (argv golden-tested, T37a/b) |
| `qdc` | `C:\ModelServe\qwen4\llama-qdc\llama-server.exe` | fork build: llama.cpp b12988 + `disk-cache-32303` (merge commit `4f7b45dbf`, source `C:\ModelServe\qwen4-build\src`, staged by `qwen4\build\build-qdc.cmd`); **disk prompt cache ON**, record `BIN=qdc DISK=on:<config-id>` |

qdc specifics (flag names verified in that source: `common/arg.cpp` `-cdisk/--cache-disk`,
`--cache-disk-max-size`; `FORK.md`):

* argv gains exactly `--cache-disk <root>\cache\<config-id> --cache-disk-max-size 65536`.
* **Per-configuration cache dir** (production PROFILES.md rule: every layout/KV type/pin
  gets its own dir): the name `q4-ctx<Ctx>-<split>-<batch>x<ubatch>-<kv(-kvv)>-pin<8hex>`
  carries ctx, split, batch x ubatch and KV types literally; the `-ot` pin and the
  `LLAMA_ARG_N_CPU_MOE` / `LLAMA_ARG_KV_OFFLOAD` / `LLAMA_ARG_MOE_CACHE_MIB` **environment**
  variables (deliberately NOT script parameters — the ladder sets them, llama.cpp reads
  `LLAMA_ARG_*`) go into the hash, so layouts differing only by them never share a cache.
* The fork REQUIRES `--cache-ram != 0` for `--cache-disk` (and the dir to exist): serve
  refuses `-CacheRam 0` on the qdc track and creates the dir at real boot only (never in
  `-DryRun`), reparse-guarded before and after. Per-dir cap 64 GiB (oldest entries evicted);
  total across dirs can grow past that - disk space is yours to watch (`check.cmd`).
* `-NoCacheDisk` (serve/start) boots qdc without any cache-disk flags.
* Real boots verify `--version` contains `4f7b45dbf` (same `-NoVerify` escape as b12973's
  `12973` check) and probe `--cache-disk`/`--cache-disk-max-size` in `--help`.
* Cache entries contain **prompt text in clear** (same caution as `logs\`), and the fork's
  `has_better`/LoRA caveats apply (FORK.md). Do not promote qdc numbers to production.
* **Graceful stop (flush) IS implemented on this track** (2026-12-05): `Q4Launch.cs` creates
  the server in its OWN hidden console (`CREATE_NEW_CONSOLE` + `CREATE_NEW_PROCESS_GROUP` +
  `STARTF_USESHOWWINDOW`/SW_HIDE - production `Launcher.cs` uses the same console design,
  kept here because the qdc shutdown save needs an attachable console), and the NEW
  `Q4Launch.exe stop <pid> <ticks>` verb is a SEPARATE sender process: it re-verifies
  creation ticks on an open handle (exit 3 mismatch, 4 failure - while the handle is held
  the PID cannot be reused, so this anchors the send), then `FreeConsole` +
  `AttachConsole(pid)` + `SetConsoleCtrlHandler(NULL,TRUE)` +
  `GenerateConsoleCtrlEvent(CTRL_BREAK, pid)` - the sender itself is spawned
  `CREATE_NO_WINDOW`, so it never even transiently shares the stopping shell's console, and
  the event targets the server's OWN process group (never group 0) and is sent EXACTLY
  ONCE (a second one makes llama-server exit without saving). `stop.cmd` default: after ALL
  existing identity + suspect checks pass AND the verified live image is the `llama-qdc`
  exe, send, then wait on the verified handle (120 s; 300 s for ctx >= 524288 read from the
  live argv, or when ctx is unknown), then the UNCHANGED verified kill pass runs as the
  backstop (an exited server counts as stopped). The wait is INTERRUPTIBLE: the holder
  creates a named event `Local\ModelServe-Qwen4-flush-abort-<run_token>` before the send;
  a concurrent `stop.cmd -Immediate` pokes it between bounded mutex retries, the holder
  wakes and runs the verified kill itself under its own lock (only the mutex holder ever
  signals - a second CTRL_BREAK is structurally impossible; the lock-free state read that
  names the event decides nothing). Reporting is observation-only, never inferred from an
  exit: CONFIRMED requires self-exit AFTER the signal **plus** a disk-cache save line
  appended to `server.err.log` (`save: saved prompt with N tokens to disk` - emitted by
  the fork's `flush_to_disk -> save_to_disk`, verified in the pinned source); a bare
  self-exit reports `exited - save NOT VERIFIED`; an interrupted window reports ABORTED;
  send failure/timeout UNCONFIRMED. Completion is claimed only by the clean/blocked
  result line, so a blocked teardown never reads as "backstop completed".
  `stop.cmd -Immediate` skips the flush entirely; start's failure cleanup, aborted boots
  and the ladder (`q4-ladder.ps1` always passes `-Immediate`) stay instant kills, and
  b12973 boots (image never under `llama-qdc`) behave exactly as before. The fork's Windows
  handler maps CTRL_C/BREAK to the cache-saving graceful exit
  (`tools/server/server.cpp:382-385`). Fixture tests T39a-f pass (suite 181/0/0, 2026-12-05); real qdc stop confirmed (ladder/RESULTS.md).
* **stop/teardown does not need `QWEN4_BIN`** in the stopping shell: both candidate exe dirs
  and `<root>\cache` join the managed-path guards (`Get-Q4ManagedPaths`) and attribution is
  root-based, so a qdc-path server is always OURS (T37i). `install.cmd` always targets
  `llama\` (b12973); stage `llama-qdc\` by hand.

```bat
:: qdc track (dev only; the fork PR is open/experimental, entries are prompt text in clear):
set QWEN4_BIN=qdc
C:\ModelServe\qwen4\win\check.cmd                :: shows the track, exe, cache dirs, flags
C:\ModelServe\qwen4\win\start.cmd -DryRun        :: argv now carries --cache-disk ...
C:\ModelServe\qwen4\win\start.cmd                :: real boot (or add -NoCacheDisk for RAM-only)
```

## Initial parameters — realistic, and every one UNVALIDATED

Flag *names/semantics* were checked against `common/arg.cpp` at the pinned b12973 commit;
*values* below are first guesses sized for this box, not measurements.

| Flag | Value | Rationale | Status |
|---|---|---|---|
| `-c, --ctx-size` | 32768 | weights alone exceed VRAM; keep KV tiny until layout is measured | unvalidated |
| `-np, --parallel` | 1 (pinned) | one slot; no concurrency surprises | pinned, not overridable |
| `--load-mode` | `mmap` | lazy paging of 47.4 GiB from NTFS; `--mmap/--no-mmap` no longer exist in this build | flag verified in b12973; behaviour unvalidated |
| `--spec-type` | `none` | MTP off: no draft-KV allocation on top of the weights (this build's default is also none — sent explicitly so the record line is provable) | flag verified; off-state asserted |
| `-SpecType draft-mtp` (serve/start/ladder) | default `none` | MTP opt-in: argv becomes `--spec-type draft-mtp --spec-draft-n-max <-SpecNMax 1..8, default 2>`, `-BackendSampling` adds `-bs` (all three names verified in `qwen4-build` `src/common/arg.cpp`); the record shows `SPEC=draft-mtp:nN[+bs]` and the qdc **disk prompt cache is forced OFF** (restore with a draft is untested); no other `--spec-draft-*` passthrough exists | flags verified; boot behaviour untested (ladder `mtp-test.ps1` only) |
| `-ngl` | 99 | offload until the cards are full, remainder stays CPU/mmap | unvalidated (may thrash) |
| `--tensor-split` | not sent | equal default until `--list-devices` order and layer sizes are re-derived for Qwen4 | deferred |
| `-ot` | not sent | per-block pins are a tuning step after the first successful boot | deferred |
| `--cache-ram` | 4096 | small RAM prompt cache; disk tier only on the `qdc` track (see "Binary tracks") | unvalidated |
| `-b` / `-ub` | not sent | build defaults; over-declaring batch on an unknown arch is production's lesson | deferred |
| `-ctk/-ctv` | not sent | f16 build default; q8_0 KV is a later memory lever, not a first-boot assumption | deferred |
| `--jinja` | on | assume the GGUF carries the chat template; `check.cmd` output + first request will prove it | unvalidated |
| `--alias` | qwen4-35b-a3b | llama.cpp ignores the requested model name — clients must use this id | — |

### Measure first (suggested order)

1. `check.cmd`, then `start.cmd -DryRun` → real start. Did official b12973 even load the
   arch? (Qwen4 support in a prerelease build is the whole reason for it — treat a loader
   refusal as a finding, not a config bug.)
2. VRAM floor during idle + a short completion (sample like production's w8 scripts did;
   `nvidia-smi --query-gpu=memory.free` at ~1 s). Expect CPU-resident experts to page on
   first requests — watch disk read and decode tok/s.
3. Context ladder 32k → 65k → 131k. **Do not assume the model's advertised long context
   (e.g. 1M) fits** — at 47.4 GiB of weights plus KV on 36 GiB of VRAM, 32k is already the
   conservative entry. Each step: record lowest free VRAM/GPU, prompt and decode speed.
4. `--moe-cache-mib` ladder (1024 → 8192 → …): GPU cache for CPU-kept experts — the flag
   exists in b12973 and is the main performance lever for this shape; it is OFF (0) initially.
5. KV types (`-ctk/-ctv q8_0`), batch/ubatch, `-Split`, `-OvTensor` pins — one at a time,
   each recorded in a qwen4 `PROFILES.md` once two data points exist. Never promote a
   production number without re-measuring here.

## Why production `start.cmd` / `install-windows.cmd` were NOT copied (design review)

- Production's stop machinery exists to deliver **CTRL_BREAK to a Launcher-owned console so
  the disk prompt cache can be saved** (10 s+, 5.8 GiB writes). This deployment sends no disk
  cache flags at all, so that whole machine would be inherited liability: a slower, more
  complex stop for nothing to flush. Here, a verified hard-kill with the identity rules above
  is the smaller and safer mechanism. `Q4Launch.cs` is a NEW minimal helper (suspended
  create + kill-on-close job + identity publication + resume gate), NOT a copy of
  `Launcher.cs` - no console-control code was inherited originally. **Update (2026-12-05,
  qdc track):** the graceful flush is now implemented with its OWN minimal machinery -
  hidden dedicated console + separate `Q4Launch.exe stop` sender (see "Binary tracks",
  T39); production's launcher design itself is still not copied.
- Production's installer downloads **b11034 / CUDA 13.4** and copies models from
  `\\wsl.localhost\...\~/.models` with a **size-only** check ("a truncation check, not a
  hash"). Qwen4 needs b12973, and size-only promotion of 47 GiB files is exactly the blind
  promotion this deployment forbids: hashes are pinned, verified, stamped.
- Production's bind resolver (wsl/lan/all + firewall hints + `LLAMA_API_KEY`) encodes a
  different exposure policy. Reusing it would couple two deployments that must not share an
  auth secret or a network posture; `qwen4/win` keeps loopback as the only default and
  creates no rules.
- The device-order assertion (`CUDA0 = 5070 Ti`) is the one production *pattern* worth
  keeping verbatim in spirit — it is re-implemented with this root's own constant, because a
  wrong silent card pick looks healthy and serves nobody.
- **Strata** work is not ported (explicitly out of scope).

## Tests

```powershell
# after install.cmd has deployed the scripts (and tests\) onto NTFS:
powershell -NoProfile -ExecutionPolicy Bypass -File C:\ModelServe\qwen4\win\tests\run-tests.ps1
# running from the repo path (\\wsl.localhost\...) also works where -File accepts UNC;
# the deployed copy avoids that question entirely.
```

**Executable scratch constraint (operator authorization, 2026-12-04):** only
`C:\ModelServe` is exempt from Norton scans on this box; executable fixtures under
Windows TEMP risk quarantine. The suite compiles REAL .exe fixtures (the Q4Launch helper
and a test-only `native-fixture.cs` "server"), so every fixture root lives under
`C:\ModelServe\qwen4-test-scratch\<unique>` - outside the live `C:\ModelServe\qwen4` and
production `win`. The suite verifies the base is a plain directory (not user work, not a
reparse point), creates only its own unique child, and cleans ONLY that child. If
quarantine or AV interference is observed, STOP and report - never work around
protection. **Reviewers re-running this suite must keep the same constraint.** Existing
model downloads are never touched.

**2026-12-05 (graceful stop):** suite 181 passed, 0 failed; scripts deployed; real qdc
boot -> `stop.cmd` -> `flush: CONFIRMED`.

Latest run: **2026-12-05, 192 passed, 0 failed, 0 skipped**. Earlier full description (run of 2026-12-04):

Run of **2026-12-04 on the Windows host (Windows PowerShell 5.1.26100): 139 passed, 0 failed,
0 skipped**, executed DIRECTLY from the UNC source
`\\wsl.localhost\<distro>\<repo>\qwen4\win\tests\run-tests.ps1`
(not a copied scratch dir). Fixture roots and all compiler TEMP/TMP stayed under unique
`C:\ModelServe\qwen4-test-scratch` children (Norton-exempt); the repo,
`C:\ModelServe\win` and the actively-downloading `C:\ModelServe\qwen4\models` were NOT
touched. Most cases are `-DryRun`/refusal paths; T16/T26-T30 exercise REAL spawned
process chains against the compiled fixture (never the real server). The OS-touching
queries run through documented test seams (`QWEN4_TEST_FAKE_LLAMA/GPU_FREE/PORT_OWNERS/
MODELS_JSON/SKIP_ASSETS/CIM_FAIL`), inert unless `QWEN4_TESTS_RUNNING=1`.

- T1 path isolation: fixture paths all under root; production-root variants (including the
  `..`-decorated form) refused; `QWEN4_ROOT` honored only under tests; seams refused outside
  tests; **junction created on the real box and detected** by the reparse guard; clean tree
  passes it
- T2 flag-probe matcher (substring traps: `--mmap` must not match `--mmap-x`)
- T3/T3b dry-run record line + argv contract (`-np 1`, `--load-mode mmap`, `--spec-type none`,
  no cache/spec/KV-draft/mmap-flag leakage); T3c-f + T37j/k MTP opt-in (`draft-mtp` flag pair
  and `-bs` in argv, record `SPEC=`, bad values die in the binder, qdc disk cache forced off)
- T4 telemetry fail-closed (refuses, and never prints the token value)
- T5 bind/auth policy (keyword binds refused; non-loopback needs `QWEN4_API_KEY`; secret never
  in output; production `LLAMA_API_KEY` never surfaces)
- T6 no blind promotion (unverified refused; drift-after-stamp refused; re-verify accepted)
- T7 no passthrough exists: `-ModelDir`, `-Bin`, `ExtraArgs` and flag-shaped tokens
  (`--api-key`, `--cache-disk`, `--spec-type`, `-np`, `-lm`, `--port`) all die in the binder
  with no argv printed; **T7b** value allowlists (`-Port 8000`, `-Ngl 999999999`,
  `-Split 50;calc`, `-Alias --api-key=x`, `-Kv q8_0 rm`, ...) refused; valid Split/OvTensor
  still accepted; **T7d** start refuses the production port
- T8 start gates (any llama-server blocks AND foreign argv never printed; occupied port
  blocks; <512 MiB/GPU blocks; `-SkipGpuCheck` passes loudly; wrong GPU count and malformed
  readings fail closed; clean dry start passes and forwards the record)
- T9 stop identity (PID-reuse refused; live process failing image/argv re-verification
  refused with the host surviving; foreign production server never a target; under-root
  server without state = refuse, never adopt; `-VerifyOnly` changes nothing;
  **stop waits on the shared start mutex and refuses while a start holds it**)
- T10 pinned manifest integrity (lengths, hosts, shard total = 50,947,469,600 bytes,
  2 GPUs expected, 512 MiB floor, and a surface check that `serve.ps1` never regrows the
  removed knobs and keeps the `RunToken` ownership parameter)
- T11 launch ownership (direct real serve boot refused without token; forged token with no
  self-record refused; copied token naming a DIFFERENT live pid refused at the self-PID leg;
  **T11d** a real serve child whose recorded OWNER identity drifted is refused - no unowned boot)
- T16 the REAL start->serve relationship end to end: an actual `start` spawn passes
  ownership (self PID + own ticks + recorded parent + live owner) and dies at the
  missing-binary gate, then the UNIFIED teardown cleans exactly its own state
- T17 junctioned deploy destinations refused BEFORE copying (`win\` and `win\tests\`,
  real junctions on NTFS)
- T18 oversized shard: refused, no resume attempt, file NOT deleted
- T19 transfer accounting: dry plans show remaining bytes per file; a real ranged `file://`
  resume completes a truncated shard to the exact pinned hash
- T20 fail-closed descendant verdict (pure, table-driven): unreadable argv/path survivors
  BLOCK; a surviving llama-named process blocks even with readable argv; own serve children
  and the own-root `Q4Launch.exe` helper are classified killable; `serve.ps1`/`Q4Launch.exe`
  from another root are unattributable and block; `conhost.exe` ignored; empty survivor set
  clean; wrapper-lost suspect scan flags under-root/unreadable llamas, ignores readable FOREIGN
- T21 oversize SECOND file: install refuses before the first shard downloads - the absent
  shard stays absent (no transfer began) and the oversized file stays on disk untouched
- T22 zip safety before extraction (real archives built in the fixture): `../` entry flagged
  traversal, `C:/` entry flagged absolute, a junction sitting at a DLL-leaf directory is
  flagged as a reparse target, and a clean zip reports no hazards
- T12 bind resolution happens in start BEFORE any launch (keyword, junk, spaced, and path
  binds all refused with 'nothing was launched or written')
- T13 recorded server that fails live identity verification: stop refuses, the wrapper
  (a real live process made to match the wrapper image/argv test) is NOT killed, no success
  claim, state kept - verified with the process still alive after stop ran
- T14 transfer-plan accounting (absent / partial->resume with remaining bytes / complete /
  oversize), used by install for both zips and shards
- T15 junction planted at the models directory (managed FILE chain) is refused before any
  read; restoring the real directory passes again (no false-positive lockout)
- **T23 strict inventories**: a simulated CIM failure makes start refuse, stop refuse (it
  may not conclude "not running"), `-VerifyOnly` report UNREADABLE, and the unified
  teardown return `blocked` with state preserved - a failed query is never an empty list
- **T24 state corruption**: garbage / legacy (pre-sentinel) / truncated / duplicate-key /
  unknown-key / PID-ticks-pairing-violating files all parse as `corrupt`; stop AND start
  refuse and preserve the file byte-for-byte (never overwrite); valid writes roundtrip
  through the sentinel schema atomically with no tmp residue; an invalid write throws
  before touching disk
- **T25 abandoned mutex**: a child process dies holding the named mutex; the next
  acquisition reports OWNED+Abandoned (not a failed wait); start refuses to clear state
  under it (conservative); stop recovers through the verified teardown; the lock is
  always released - the following acquisition is clean
- **T26 Q4Launch helper protocol (real exe + fixture child)**: wrong wrapper ticks refused
  (exit 3, nothing published); wrapper death BEFORE resume job-kills the suspended child
  (exit 10); publication happens BEFORE any child instruction runs (argv file absent
  pre-resume) with handle ticks == .NET ticks; wrapper death AFTER resume job-kills the
  running child (exit 11); child self-exit code propagated exactly; **T26e** intentionally
  delayed publication (`pub_delay_ms` test seam, event created 1.5 s before pub): the
  opener succeeds on FIRST sight of pub with no retry - the opener cannot race event
  creation; **T26f** x64 ABI of the complete documented job struct (144 bytes, LimitFlags
  at offset 16, no size probing); **T26g** forced helper crash exactly at the creation
  boundary (`create_delay_ms` seam, child suspended pre-publication): atomic JOB_LIST
  membership means the kernel destroys the child - no suspended orphan, wrapper untouched
- **T27 full real chain** (start -> serve -> Q4Launch -> fixture "server" on a test port):
  boots to ready with the native PID published in state; the fixture's received argv and
  stdout/stderr logs match the assembled command exactly (port policy unchanged); verified
  stop kills the recorded chain, confirms exits, removes state
- **T28 launch/stop concurrency**: with the fixture's listen delayed, the native PID+ticks
  are already in state (published before readiness); a concurrent stop succeeds cleanly
  through the same lock, a concurrent second start refuses, and the racing start exits
  failed without touching the newer state
- **T29 wrapper crash**: killing the wrapper mid-service makes the kill-on-close job
  destroy the native child (no orphans); state survives; the next stop verifies gone
  (no inferred kills) and removes state
- **T30 native failure paths**: fixture early-exit and an allocation-failure stderr line
  both abort the boot with unified verified cleanup and state removal
- **T31 install coordination**: install refuses while the shared lock is held, refuses
  over a live recorded deployment and over corrupt state (file preserved); `-DryRun` is
  read-only and lock-free
- **T32 compiler temp/executable placement**: harness and spawned-child `GetTempPath`
  resolve under the exempt scratch namespace; a watcher confirms Add-Type + csc confine
  created files and the compiled exe to the exempt dir; `Invoke-Q4CompileScoped` scopes
  production compiler TEMP under the root and restores it
- **T33 UNC / provider-qualified source path** (coordinator CS2001 regression): running
  directly from `\\wsl.localhost\...` made `Resolve-Path .Path` provider-qualify the source
  dir, and that string reached `csc.exe` literally (CS2001, failing T18/T19b/T21).
  `Get-Q4PlainPath` strips the `Microsoft.PowerShell.Core\FileSystem::` prefix at every
  native-compiler boundary; T33 forces a fresh helper compile from a provider-qualified
  source dir and asserts it succeeds. The full suite is also run directly from the UNC
  source, not only a copied scratch dir.
- **T34 strict port discovery**: missing `Get-NetTCPConnection` and a failing query both
  yield UNREADABLE and refuse the start (never "free"); a real free port is a successful
  snapshot with no matching row (Ok); an occupied port is refused with pid only and no
  secret echoed; check reports UNREADABLE honestly.
- **T35 real-provider port classification** (no seams in the decision path): the query
  shape is asserted (unfiltered `-State Listen` snapshot, never a port filter - measured
  on this box 2026-12-04 that a filtered no-match throws `ObjectNotFound`/
  `CmdletizationQuery_NotFound`, the SAME category a broken/missing cmdlet throws via
  `CommandNotFoundException`, so category-only "free" classification is unsound); a real
  loopback listener yields the actual owner pid, the closed port reads Ok+empty via the
  successful snapshot; shadow cmdlets throwing the no-match identity, the
  CommandNotFound collision, and access-denied all read UNREADABLE; the unfiltered no
  match (zero-listeners machine) reads UNREADABLE too, and the start gate refuses
  end-to-end instead of presenting the port as free.
- **T36 stop no-state attribution**: `Get-Q4LlamaAttribution` is tri-state (under-root /
  unattributable / provably-foreign) and an unattributable llama-server (unreadable path
  OR argv - a possible server of this tree) refuses the no-state stop with no "not
  running" claim and no argv echo, in `stop` and `-VerifyOnly` alike; a readable foreign
  path+argv still passes through (no false refusal).
- **T37 QWEN4_BIN tracks + qdc disk cache**: default and explicit `b12973` dry-run argv is
  byte-identical to the golden contract (no cache-disk flags, `BIN=fixed DISK=off`); `qdc`
  dry-run maps to `<root>\llama-qdc\llama-server.exe` and appends `--cache-disk <root>\cache\
  q4-ctx..-<split>-<b>x<u>-<kv>-pin<8hex> --cache-disk-max-size 65536` (record `BIN=qdc
  DISK=on:...`, cache root NOT created by a dry-run); the ncmoe env moves the pin hash;
  `-NoCacheDisk` (serve and via start) drops the flags; `-CacheRam 0` on qdc is refused
  (fork constraint); unknown `QWEN4_BIN` values die in config for serve AND start with no
  argv printed; and stop attributes a `llama-qdc`-path server as OURS with `QWEN4_BIN` unset.
- **T39 graceful qdc stop** (2026-12-05, added; NOT yet run on the host): sender identity
  (wrong ticks -> exit 3, nothing sent, child alive); recipient scope (CTRL_BREAK reaches
  ONLY the verified server's dedicated console + own group: fixture marker + clean exit 0,
  sender/wrapper/unrelated console process untouched); flush CONFIRMED only with log
  evidence - a qdc-path fixture that self-exits AND appends the fork's save line
  (`server-slot-sched.cpp` format) to server.err.log; UNCONFIRMED via a signal-ignoring
  chain (bounded wait -> unchanged verified kill); ABORTED when a concurrent
  `stop -Immediate` interrupts an in-flight flush window and the kill completes in seconds
  (T39f); `-Immediate` never sends (T27c additionally asserts b12973 stays
  flush-silent). Needs `stop.ps1 -Immediate`, the `QWEN4_TEST_FLUSH_WAIT_MS` seam and the
  redeployed `Q4Launch.exe` (stop verb) - old helper exits 4 -> unconfirmed -> kill.

Not covered (needs a real boot): anything that execs the REAL `llama-server.exe`, health-poll
behaviour against the real server, mmap paging, actual VRAM, real `--version`/`--help` output
formats, and the install E2E path against the genuine (not fixture-built) pinned archives.

## Known limitations

- The behavioural suite HAS run on the Windows host (see Tests), but no script has
  ever exec'd the real `llama-server.exe` here: probe output formats (`--version`,
  `--help`, `--list-devices`) are the untested remaining surface - the full-chain tests
  (T27-T30) exercise the launch/stop/crash protocol against a compiled FIXTURE exe, not
  the real binary. First real boot belongs behind `check.cmd` + `start.cmd -DryRun`.
- **Job-object struct is the COMPLETE documented layout**: `JOBOBJECT_EXTENDED_LIMIT_INFORMATION`
  includes `JobMemoryLimit`, `PeakProcessMemoryUsed`, `PeakJobMemoryUsed` after
  `ProcessMemoryLimit` (winnt.h, verified against Microsoft Learn) - 144 bytes on x64.
  `Q4Launch.cs` declares it exactly and passes `Marshal.SizeOf`; there is NO size probing
  or fallback. The x64 ABI (size 144, LimitFlags offset 16) is asserted by T26f, and
  kernel acceptance + kill-on-close are proven by the fixture wrapper-crash tests
  (T26b/c/e, T29).
- **Publication identity is handle-based**: the helper reads PID + creation time from the
  real process handle (stronger than CIM, which can lag for a suspended process). Stop
  still re-verifies image/argv/parentage through CIM at teardown time; an unreadable CIM
  there is ambiguous and refuses (never "gone").
- Cleanup BLOCKED path (survivor that cannot be proven gone): the decision table is
  unit-tested (T20), the unreadable-inventory branch runs end to end (T23e), and the
  stop-side equivalent runs end to end (T13), but no test leaves a genuinely unkillable
  child of a live boot to drive that branch through `start` - killing fixture children
  always succeeds here. The scan, verdict and state-preservation wiring are the same code
  the tested paths execute.
- **Job containment scope**: kill-on-close covers the native child and any descendants
  that stay in the job. A child that explicitly breaks away from the job would escape
  that guarantee; llama-server is not known to do this, but it is unverified with the
  real binary. The strict final scan + preserved state are the backstop (blocked, not
  silently clean). Atomic creation-time assignment (`PROC_THREAD_ATTRIBUTE_JOB_LIST`)
  requires Windows 10+/Server 2016+; on older Windows `CreateProcess` fails and NO child
  is created (fail-closed - there is no racy post-creation-assignment fallback).
- **Abandoned-mutex recovery is deliberately conservative**: what a dead lock holder was
  doing mid-operation cannot be proven, so start/install refuse rather than repair;
  stop resolves only through the verified teardown. This is a design choice, not an
  automatic recovery guarantee.
- Install's extraction hazards are unit-tested against real built zips (T22); the suite's
  install runs use `QWEN4_TEST_SKIP_ASSETS`, so the guard has not yet seen the genuine
  b12973 archives. The first real `install.cmd` exercises it, and it refuses rather than
  extracts blindly.
- b12973 is an upstream **prerelease**; the Qwen4 GGUF arch support inside it is unverified
  on this box until the first load.
- The 32k default may still fail: if it does, the boot log (allocation failure patterns are
  matched during the poll and abort with cleanup of THIS tree's processes only) is the
  evidence — record it here rather than guessing.
- Logs may contain prompt text (server stderr); `models.verified.txt`/state files contain no
  secrets. Treat `logs\` with the same care as production's.
- No vision yet: `mmproj-F16.gguf` (899,283,200 B, sha256 `3805de49141d2695d7d399ec67766b9f9d9b5f7b00050c1f3e78b3793be77ac6`) exists upstream and can join a later profile.

## Future (documented, deliberately NOT downloaded now)

- **Expert cache**: `--moe-cache-mib` ladder above — the main lever for a 35B-A3B on 36 GiB.
- **`UD-Q4_K_XL`** (33.75 GiB total: `24719106144` + `11520258240`, shas
  `c70ce391…` / `419b9385…`) — the likely daily quant if Q6_K pages too much; pin properly
  in config before use.
- **`Q8_0`** (55.9 GiB total) — reference quality only; explicitly not part of any default
  download (it does not fit this box's VRAM any better than Q6_K — 2 shards,
  `38232743776` + `21760487616`).
- **MTP draft** (`MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf`, 1.87 GiB): re-enable speculation only
  after the base boot is measured, as an explicit `-SpecType draft-mtp` experiment (default
  profile pins `--spec-type none`; the draft-passthrough ban — only `--spec-draft-n-max`
  survives — exists to keep the record honest).
- Longer-context ladder and, if it ever earns it, a qwen4 `PROFILES.md` mirroring the
  production one. Disk cache: available NOW on the `qdc` track ("Binary tracks"); what is
  still missing is the save-time cost model for this shape (production: 0.93-0.96 s/GiB
  synchronous writes at graceful stop - a path qwen4 does not even have yet).
