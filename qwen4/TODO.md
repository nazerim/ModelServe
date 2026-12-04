# Qwen4 Windows work tracker

This tracks the separate Qwen4-35B-A3B Windows server. The Qwen3.8 server and
its binaries remain separate. Do not treat proposed profiles or estimates as
measured results.

## Ladder safety and measurements

- [ ] Review and validate the additive ladder-safety checks. They must not
  execute a ladder until the prerequisites below are implemented and tested.
- [ ] Integrate a fail-closed, independently monitored per-GPU watchdog before
  the suspended server is resumed. Abort on lost or stale telemetry and below
  400 MiB free; record the 512 MiB target and any misses.
- [ ] Define and verify the exact Qwen4 restoration recipe, including its
  authenticated `0.0.0.0:8001` bind; do not use Qwen3.8 as a restore target.
- [ ] During an explicitly confirmed exclusive maintenance window, measure
  64K, 128K, 192K and 256K contexts with the default layout. Choose two
  additional layouts after inspecting baseline placement. Record per-GPU
  minima, actual prompt length, reuse, smoke results and restoration.
- [ ] Distinguish a short `2+2` smoke test from a near-capacity context test;
  validate retrieval and truncation separately.

## Qwen3.8 branch improvements for Qwen4

- [ ] Inventory the exact changes in the Qwen3.8 Windows branch against the
  Qwen4 server's official b12973 build before selecting patches.
- [ ] Investigate porting the custom `q8_0`/`q4_0` FlashAttention kernel.
  Verify build compatibility, output quality, VRAM and speed on Qwen4.
- [ ] Investigate rebasing the persistent disk prompt-cache work (upstream
  PR 32303) onto a Qwen4-compatible build. Verify compatibility, cache
  isolation, restart recovery and privacy implications.
- [ ] Keep a separate, reversible Qwen4 binary; do not replace the tested
  Qwen3.8 server or assume its measured settings transfer to Qwen4.

## Other follow-up

- [ ] Evaluate upstream CPU expert offload and GPU expert caching for Q6/Q8.
- [ ] Investigate Strata's Qwen4 support and selective KV streaming on native
  Windows; track upstream status and verify mixed-GPU behavior before use.
- [ ] Test MTP, vision and client tool calling independently.
- [ ] Investigate the unexpected refusal to a simple instruction and the
  `reasoning_effort=off` / `enable_thinking` template interaction.
- [ ] Update the Windows runbook with verified results and current bind policy.

## Ladder status (2026-12-04)

- [x] Short-smoke context ladder run with `ladder/q4-ladder.ps1`; see `ladder/RESULTS.md`.
- [ ] Near-capacity prompt at 192K with `-Split 18,24`; then consider `-Kv q8_0` for 256K.
- The guarded watchdog is parked on branch `qwen4-watchdog-wip` (unfinished, not deployed).

## After the 2026-12-05 overnight run (see PROFILES.md)

- [ ] Review the llama.cpp branch `qwen4-kvstream` in `C:\ModelServe\qwen4-build\src` (commits a7d267c0a,
  543a6109d, 4f7b45dbf; local only) before any push.
- [ ] Clean stop for the qdc build so the shutdown disk-cache save runs.
- [ ] KV streaming for quantized K/V (selected rows via `kv_rows`; decode first).
- [ ] KV streaming at 512K/1M needs incremental staging instead of whole-cache copies.
- [ ] Repeat-run, multi-turn and daytime-desktop headroom checks before making a long profile default.
