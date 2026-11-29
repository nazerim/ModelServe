# ModelServe on Windows: usage

Use the `.cmd` files. The execution policy on this box blocks direct `.ps1` calls. Profiles and limits: [PROFILES.md](PROFILES.md).

## Daily

    start.cmd              q5 (default); waits until the model is loaded
    start.cmd q4           q4
    stop.cmd               clean stop; the server saves its prompt cache
    check.cmd              preflight check
    start.cmd q4 -WhatIf   show the command; starts nothing
    serve.cmd -DryRun      show the command line

Memory fallback:

    start.cmd q5 -KvV q4_0
    start.cmd q4 -KvV q4_0

Only one server can run. Stop it before you change the profile.

## Clients

The default bind is `0.0.0.0`. An API key (`LLAMA_API_KEY`, User scope) is required.

| From | Base URL |
|---|---|
| this PC | `http://127.0.0.1:8000/v1` |
| WSL | the WSL adapter address that `start.cmd` prints |
| LAN | the LAN address that `start.cmd` prints |

Model name for both profiles: `qwen3.8-27b`. The server does not check the model name in a request.

Firewall: LAN clients need an inbound rule for TCP 8000. Keep it limited to local subnets. `start.cmd` prints a suggested command; run it only if clients cannot connect. Traffic is plain HTTP. Do not forward the port on the router.

## Common switches

| Switch | Meaning |
|---|---|
| `-Tier small\|medium\|large\|max` or `-Ctx N` | smaller context |
| `-Bind loopback\|wsl\|lan\|all` | who can connect (default `all`) |
| `-Kv`, `-KvV`, `-KvDraft` | KV cache types |
| `-Split`, `-OvTensor`, `-Batch`, `-Ubatch` | layout and batch |
| `-Spec none` | no MTP draft (less VRAM, slower decode, faster prompt) |
| `-ImageMinTokens`, `-ImageMaxTokens` | image token limits (profile: 1024, 2048) |
| `-CacheRam N` | RAM prompt cache in MiB (profile: 32768) |
| `-CacheDir`, `-CacheMax`, `-NoCacheDir` | disk cache |
| `-Track 28092\|prebuilt` | older server builds |
| `-TimeoutSec N` | start wait (default 900) |

A switch wins over an environment variable. An environment variable wins over the profile value. Windows does not receive WSL variables unless they are listed in `WSLENV`.

## Stop

- `stop.cmd` stops only the server that `start.cmd` started. It waits up to 300 s for a clean exit.
- `STOP INCOMPLETE`: a process is still running. Check the message before you start again.
- `stop.cmd -Force` kills at once. Unsaved prompt cache is lost.
- A foreground `serve.cmd` server: press Ctrl-C.

## Troubleshooting

| Symptom | Check |
|---|---|
| "is not digitally signed" | use the `.cmd` file |
| start refuses, port or server in use | `stop.cmd`, then `check.cmd` |
| boot hangs with no error | antivirus history |
| out of memory | close GPU-heavy programs, or use the memory fallback |
| 401 | the key must be in the User scope, not only in one terminal |
| LAN client cannot connect | firewall rule and the printed address |
| slow after a reboot | GPU power limits and other GPU programs |

Server log: `C:\ModelServe\logs\server32303-<time>.log`. `server.out.log` and `server.err.log` hold the script output. Logs and cache files can hold prompt text.

## GPU power

    Set-NvidiaPowerLimits.cmd -VerifyOnly
    Set-NvidiaPowerLimits.cmd -Watts3080 220 -Watts5070Ti 275    (Administrator prompt)

This one-time change is lost at a reboot or driver reload. The boot task is installed and applies 220 / 275 W again at boot. To change the boot values, run `install-power-limits.cmd -Watts3080 N -Watts5070Ti N` from an Administrator prompt. `install-power-limits.cmd -Status` shows if the task is registered.
