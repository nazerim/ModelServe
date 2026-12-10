# Qwen4 Windows work tracker

This tracks the separate Qwen4-35B-A3B Windows server. The Qwen3.8 server and
its binaries remain separate. Do not treat proposed profiles or estimates as
measured results.

## Ladder safety and measurements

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

## Open after 2026-12-05 (details in HANDOVER.md)

- [x] Clean stop with shutdown disk-cache save; f16 KV streaming and compact indexer to 1M, all experts on GPU.
- [ ] A1 acceptance (selected-row decode, q8/q4): decode perplexity, VEC trace, edit/restore, long run, install.
  2026-12-06: A1 is the chosen path for fork speed. Rebuilt at qwen4-a1 03a7db60b; boot gates PASS at 256K (decode 78 t/s at 229K, 5x identical, floor ok); n=1 termbench screen running; forced-decode NLL tool in ~/Projects/strata/win/quality/forced_nll. Details: ~/Projects/strata/HANDOVER.md (A1 section).
- [ ] 896K profile: restore >= 512 MiB on the 5070 Ti.
- [ ] Quantized K/V streaming (A2); MTP verify cost under streaming.
- [ ] Repeat-run, multi-turn and stability checks before making a long profile default.
