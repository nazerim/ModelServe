# ModelServe on native Windows (C:\ModelServe)

- [PROFILES.md](PROFILES.md): the q5 and q4 profiles, memory fallback, measured results and limits.
- [USAGE.md](USAGE.md): commands and troubleshooting.

Notes for older setups (q3, q4s, the 10 GB 3080, PR 28092) are in the git history of this file.

## Layout

| Path | Content |
|---|---|
| `C:\ModelServe\win\` | running copy of these scripts |
| `C:\ModelServe\llama-cuda32303\` | default server build (`-Track 32303`) |
| `C:\ModelServe\llama-cuda32303-nofa\` | same source without the `q8_0-q4_0` kernel (rollback) |
| `C:\ModelServe\llama-cuda28092\`, `llama\` | older tracks `-Track 28092` and `-Track prebuilt` (not retested with the new scripts) |
| `C:\ModelServe\models\` | GGUF files and `mmproj-F16.gguf` |
| `C:\ModelServe\cache\` | disk prompt cache, one directory per setup |
| `C:\ModelServe\logs\` | server logs and benchmark CSV files |

## Build

Source: `github.com/nazerim/llama.cpp-disk-cache`, branch `disk-cache-32303`. Recipe: `FORK.md` in that branch.
On this box: `C:\ModelServe\spike\build-cuda-32303-fa.cmd` with `cuda-opts-fa.cmake`. `GGML_CUDA_FA_QUANTS` must include `q8_0-q4_0`. Without it, q8_0/q4_0 KV runs on a slow f16 path.

`Launcher.exe` is not in git. Build it before the first start (`-Track 32303` needs it):

    C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe /nologo /out:C:\ModelServe\win\Launcher.exe C:\ModelServe\win\Launcher.cs

`Launcher.exe` starts the server. `serve.ps1` runs it for `-Track 32303`, and it runs the server in its own console, so `stop.cmd` can send CTRL_BREAK. The server then saves its prompt cache and exits. `install-windows.cmd` does not start the server, does not build `Launcher.exe` (it only copies `Launcher.cs`), and does not install the 32303 server.

## Things to know about this box

- CUDA0 is the 5070 Ti (it also drives the desktop). CUDA1 is the 3080. `--tensor-split` counts layers, not GB. The script checks the device order.
- Only some layers hold KV cache that grows with context. One layer step can move about 800 MiB at 256k.
- Antivirus: Norton can pause or quarantine new executables. `C:\ModelServe` is excluded. Check Norton history if a boot hangs with no error.
- GPU power: the normal limits are 220 W (3080) and 275 W (5070 Ti). A scheduled task, `ModelServe NVIDIA Power Limits`, applies them at each boot (scripts in `C:\ProgramData\ModelServe\win`, log `C:\ProgramData\ModelServe\power-limits.log`). Check with `install-power-limits.cmd -Status`. A non-elevated task search does not show this task. Resets under GPU load happened with the earlier hardware (32 GB RAM, 10 GB 3080); the cause was not confirmed. Power comparison: PROFILES.md.
- Free VRAM changes with desktop use.

## Benchmark scripts

- `w8-recert.ps1`: boot tests, and `-Bench` / `-BenchLong` speed tests. It starts and stops its own server.
- `w8-image.ps1`: copy of `w8-recert.ps1` with an added image step (`-BenchImage`). The two files are not merged yet.

The WSL harness scripts (`*-from-wsl.sh`, `wsl-harness.sh`) still use the retired profiles. They do not work with q5/q4 without changes.
