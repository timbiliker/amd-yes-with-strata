# AMD YES with Strata

[English](README.en.md) | [中文](README.md)

**Qwen4-35B-A3B on an RX 7600 XT (8GB, gfx1102)**, while the **Radeon 780M iGPU (gfx1103) runs the image reader, permanently resident** — one card does the LLM, the other reads pictures. As of writing (2026-12), the same combination was not found in any Strata upstream issue or GitHub record, so this recipe is likely a first-of-its-kind attempt.

## Hardware and versions

| Item | Value |
|---|---|
| CPU / iGPU | AMD Ryzen 7 7840H (Radeon 780M, gfx1103) |
| dGPU | AMD Radeon RX 7600 XT 8GB (gfx1102, external over OCuLink) |
| RAM | 32GB; BIOS UMA Frame Buffer reserved at **2GB** for the iGPU |
| Strata App | 0.2.41 |
| Engine / Control | 0.1.93 (`q4_lite`, `windows-x86_64-hip`) |
| Model | Qwen4-35B-A3B, GSQ-RCO-IQ3_XXS quantization (pack + native GGUF), 200K context, KV int8 |

## Measured results (engine log figures)

Cold prefill (every request carries a fresh prefix, `0 reused`), temperature 0:

| Test | Prompt tokens | Prefill | Decode |
|---|---:|---:|---:|
| T2 (7.4K, single-document summary) | 7,396 | **1,063 tok/s** (mean of two runs) | **64.1 tok/s** |
| T4 (24.6K, four-document summary) | 24,569 | **1,423 tok/s** (mean of two runs) | **55.8 tok/s** |

- Details: [docs/bench-20261225-prefill-decode.md](docs/bench-20261225-prefill-decode.md)
- Full tuning A/B record (~80 variants): [docs/tuning-20261222.md](docs/tuning-20261222.md); the best decode medians at the time were T2 **73.9** and T4 **67.0** (engine 0.1.89, `--vram-reserve-mib 64`), slightly lower here when re-measured through the App path.

## Key configuration

Full run config: [config/strata-qwen4-35b-a3b-gsq-rco-iq3_xxs.json](config/strata-qwen4-35b-a3b-gsq-rco-iq3_xxs.json). Highlights:

- Engine args: `--max-context 204800`, `--kv int8`, `--prefill auto`, `--kv-resident 20480`, `--ram-keep-gib 4`, `--adapt-every 2 --adapt-swaps 192 --adapt-decay 0.92`, `--spec 8 --draft-conf 0.7 --draft-cap 8` (custom DFlash2 draft pack), `--vram-reserve-mib 128`
- cvec: `cvec-nht.gguf:1.0`, `project` mode, layers 1..39
- Environment variables:
  - `STRATA_PREFILL_CPU_SHARE=auto`
  - `STRATA_ARENA_PIN_GIB=8` — under a 2GB UMA budget this drops the pin pool from 20 GiB to 8 and fixes HIP error 719 at engine start (Windows pinned-memory budget, see upstream #3555)
  - `STRATA_HC_Q8=0`, `STRATA_WMMA_GEMM=1`, `STRATA_Q6_PACKED=0`
  - `STRATA_HIPBLASLT_TUNING=<repo>/tuning/gfx1102-hipblaslt-100500.txt` — the built-in 0.1.93 table has no gfx1102 entries, so this table is loaded via the env var
- Vision reader: `vision.gpu=true`, `cuda_device=1` (second card, i.e. the 780M), GPU binary `strata-vision-hip.exe` with CPU fallback `cpu_exe`, `elastic=false` (**resident**: starts together with the model and never idles out)

Notes: in the config, `args` / `user_args` / `args_written` are authoritative; `args_derived` is a snapshot derived by the App and kept for reference. The `%LOCALAPPDATA%` placeholders are expanded to real paths by [scripts/restore-strata-config.ps1](scripts/restore-strata-config.ps1) on restore.

## Image reader on the AMD iGPU (the core trick of this repo)

Full write-up with all the pitfalls: [docs/vision-reader-on-iGPU.md](docs/vision-reader-on-iGPU.md). In short:

1. Strata can pin the image reader to another GPU (`vision.cuda_device`, upstream #408). HIP enumerates **0 = RX 7600 XT**, **1 = Radeon 780M** on this machine, so the config sets `cuda_device: 1`.
2. Strata 0.2.41's Qwen4 compatibility check picks the 780M (~16GB shared memory) as the main card, decides gfx1103 is unsupported and greys out "Load model". Fix: in Control's `strata_mcp.py`, mark an integrated AMD card unusable whenever a discrete AMD card exists (same rule the NVIDIA iGPU already had):
   ```python
   if any(g.get("usable") and not g.get("uma") for g in amd):
       for g in amd:
           if g.get("uma") and g.get("usable"):
               g["usable"], g["problem"] = False, "integrated graphics: Strata uses the discrete AMD card in this computer"
   ```
   Patch script: [scripts/reapply-strata-igpu-fix.ps1](scripts/reapply-strata-igpu-fix.ps1).
3. BIOS UMA at 2GB is what lets the GPU reader actually get usable memory (at 1GB it reported `GPU copy failed` and fell back to CPU).
4. Resident reader log on the 780M:
   ```text
   strata-vision: own tower (qwen3vl_merger, 27 layers, width 1152) loaded in 1.1 s, on the GPU
   strata-vision: warmed up at 289 image tokens in 1.1 s, 907 MiB of GPU memory
   ```
   Verified with Windows GPU counters: the reader process shows up only on the 780M adapter (LUID `0x147aa`), zero on the RX 7600 XT (`0x12a40`); all main-engine VRAM stays on the RX 7600 XT.

## Reproduce / recover after a Strata update

Strata updates overwrite files under AppData and `components`, plus this run config:

1. `scripts\reapply-strata-igpu-fix.cmd` — re-apply the iGPU patch to Control and restart its Python process (warns and skips when the anchor line moved, so a manual diff against the new code may be needed).
2. `scripts\restore-strata-config.cmd` — copy the config back into `%LOCALAPPDATA%\Strata\install\`, expanding the `%LOCALAPPDATA%` placeholders (the old file is backed up first).
3. A Strata update may rewrite the engine-version path inside `vision.exe` / `vision.cpu_exe`; check against the new `components\shapes\q4_lite\engine\<version>\`.
4. The `D:\AI\...` data directories in the config (model, pack, cvec, draft pack) are local paths; replace them with your own directories on another machine.

The scripts need no admin rights; the Python compile check uses Strata's bundled `%LOCALAPPDATA%\Programs\Strata\control\python\python.exe`.

## Upstream references

- [#408](https://github.com/stratabox/strata/issues/408): `vision.cuda_device` (multi-GPU image-reader device selection)
- [#3555](https://github.com/stratabox/strata/issues/3555): Windows HIP pinned-memory budget / startup failures
- [#7563](https://github.com/stratabox/strata/issues/7563), old docs/IMAGES.md figures: historical slow 780M vision records (a different reader path, not the own-tower used here)
- #9116 (community data point): ~91 tok/s for Qwen4 on a 16GB RX 7600 XT — with 8GB and ~24% of experts resident in VRAM, 55-74 tok/s is the expected range

## License

[MIT](LICENSE)
