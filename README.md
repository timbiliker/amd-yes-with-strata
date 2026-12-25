**[English](README.en.md)** | 中文

# AMD YES with Strata

在 **RX 7600 XT（8GB, gfx1102）上跑 Qwen4-35B-A3B 主引擎**，同时用 **Radeon 780M 核显（gfx1103）常驻做图片识别器**——一张卡跑 LLM、另一张卡读图。写这个仓库时（2026-12），在 Strata 上游 issue / GitHub 上没有找到同样的组合记录，算是这套配方的全网首试。

## 硬件与软件版本

| 项 | 值 |
|---|---|
| CPU / iGPU | AMD Ryzen 7 7840H（Radeon 780M, gfx1103） |
| dGPU | AMD Radeon RX 7600 XT 8GB（gfx1102，OCuLink 外接） |
| 内存 | 32GB；BIOS UMA Frame Buffer 预留 **2GB** 给核显 |
| Strata App | 0.2.41 |
| 引擎 / Control | 0.1.93（`q4_lite`, `windows-x86_64-hip`） |
| 模型 | Qwen4-35B-A3B，GSQ-RCO-IQ3_XXS 量化的 pack + native GGUF，200K 上下文，KV int8 |

## 实测结果（引擎日志口径）

冷启动（每个请求都是全新前缀、`0 reused`），温度 0：

| 测试 | Prompt tokens | Prefill | Decode |
|---|---:|---:|---:|
| T2（7.4K，单文档摘要） | 7,396 | **1,063 tok/s**（两轮均值） | **64.1 tok/s** |
| T4（24.6K，四文档摘要） | 24,569 | **1,423 tok/s**（两轮均值） | **55.8 tok/s** |

- 明细：[docs/bench-20261225-prefill-decode.md](docs/bench-20261225-prefill-decode.md)
- 完整调优 A/B 记录（约 80 组对照）：[docs/tuning-20261222.md](docs/tuning-20261222.md)；当时的最佳 decode 中位为 T2 **73.9**、T4 **67.0**（引擎 0.1.89，`--vram-reserve-mib 64`），本次复测在 App 路径下略低。

## 关键配置

完整 run config：[config/strata-qwen4-35b-a3b-gsq-rco-iq3_xxs.json](config/strata-qwen4-35b-a3b-gsq-rco-iq3_xxs.json)。要点：

- 引擎参数：`--max-context 204800`、`--kv int8`、`--prefill auto`、`--kv-resident 20480`、`--ram-keep-gib 4`、`--adapt-every 2 --adapt-swaps 192 --adapt-decay 0.92`、`--spec 8 --draft-conf 0.7 --draft-cap 8`（DFlash2 自定义草稿包）、`--vram-reserve-mib 128`
- cvec：`cvec-nht.gguf:1.0`，`project` 模式，layers 1..39
- 环境变量：
  - `STRATA_PREFILL_CPU_SHARE=auto`
  - `STRATA_ARENA_PIN_GIB=8` —— 2GB UMA 下把 pin 预算从 20 GiB 降到 8，修复启动时的 HIP error 719（Windows pinned-memory budget，参见上游 #3555）
  - `STRATA_HC_Q8=0`、`STRATA_WMMA_GEMM=1`、`STRATA_Q6_PACKED=0`
  - `STRATA_HIPBLASLT_TUNING=<repo>/tuning/gfx1102-hipblaslt-100500.txt` —— 0.1.93 的内置表缺 gfx1102 条目，用这份表经 env 启用
- 视觉读取器：`vision.gpu=true`、`cuda_device=1`（第二张卡，即 780M）、GPU 版 `strata-vision-hip.exe` + CPU fallback `cpu_exe`、`elastic=false`（**常驻**，随模型一起启动，不再闲置退出）

注意：config 里以 `args` / `user_args` / `args_written` 为准；`args_derived` 是 App 自己派生的历史快照，保留作参考。`%LOCALAPPDATA%` 占位符由 [scripts/restore-strata-config.ps1](scripts/restore-strata-config.ps1) 在恢复时展开成实际路径。

## AMD 核显做图片识别器（本仓库的核心玩法）

机制与坑的完整记录：[docs/vision-reader-on-iGPU.md](docs/vision-reader-on-iGPU.md)。要点：

1. Strata 支持把图片读取器钉在另一张 GPU 上（上游 #408 的 `vision.cuda_device`）。本机 HIP 枚举顺序为 **0 = RX 7600 XT**、**1 = Radeon 780M**，所以配置写 `cuda_device: 1`。
2. Strata 0.2.41 的 Qwen4 兼容性检查会把共享内存显示更大的 780M（~16GB）当成主卡，判定 gfx1103 不支持 Qwen4，导致 “Load model” 变灰。修复：在 Control 的 `strata_mcp.py` 里，当存在可用的 AMD 独显时把 AMD 核显标记为 unusable（与既有 NVIDIA 核显规则同样处理）：
   ```python
   if any(g.get("usable") and not g.get("uma") for g in amd):
       for g in amd:
           if g.get("uma") and g.get("usable"):
               g["usable"], g["problem"] = False, "integrated graphics: Strata uses the discrete AMD card in this computer"
   ```
   补丁脚本见 [scripts/reapply-strata-igpu-fix.ps1](scripts/reapply-strata-igpu-fix.ps1)。
3. BIOS UMA 设为 2GB 后，GPU reader 才能真正分到可用显存（1GB 时曾报 `GPU copy failed` 回退 CPU）。
4. 读取器常驻日志（780M 上）：
   ```text
   strata-vision: own tower (qwen3vl_merger, 27 layers, width 1152) loaded in 1.1 s, on the GPU
   strata-vision: warmed up at 289 image tokens in 1.1 s, 907 MiB of GPU memory
   ```
   用 Windows GPU 计数器验证过：读取器进程只出现在 780M 适配器（LUID `0x147aa`）上，RX 7600 XT（`0x12a40`）为 0；主引擎的显存全部在 RX 7600 XT。

## 复现 / Strata 更新后恢复

Strata 升级会覆盖 AppData、components 下的文件和本 run config：

1. `scripts\reapply-strata-igpu-fix.cmd` —— 重新给 Control 打核显补丁并重启 Control 进程（锚点找不到时会警告并跳过，需要人工对照新版本代码）。
2. `scripts\restore-strata-config.cmd` —— 把 config 复制回 `%LOCALAPPDATA%\Strata\install\`，自动展开 `%LOCALAPPDATA%` 占位符（旧文件先备份）。
3. Strata 更新可能改写 `vision.exe` / `vision.cpu_exe` 里的引擎版本号路径；按新版本 `components\shapes\q4_lite\engine\<version>\` 手动核对。
4. config 里 `D:\AI\...` 的数据目录（模型、pack、cvec、草稿包）是本机路径，换机器时替换成自己的目录即可。

脚本不依赖管理员权限；Python 编译校验使用 Strata 自带的 `%LOCALAPPDATA%\Programs\Strata\control\python\python.exe`。

## 上游参考

- [#408](https://github.com/stratabox/strata/issues/408)：`vision.cuda_device`（多 GPU 图片读取器选卡）
- [#3555](https://github.com/stratabox/strata/issues/3555)：Windows HIP pinned memory budget / 启动失败一类问题
- [#7563](https://github.com/stratabox/strata/issues/7563)、docs/IMAGES.md 旧数据：780M 做 vision 的历史慢速记录（另一条 reader 路径，不是本文的 own-tower）
- #9116（社区数据点）：16GB RX 7600 XT 上 Qwen4 约 91 tok/s —— 8GB + ~24% 专家常驻显存时 55-74 tok/s 属预期范围

## License

[MIT](LICENSE)
