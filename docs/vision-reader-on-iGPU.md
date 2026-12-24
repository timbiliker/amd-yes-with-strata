# Radeon 780M 常驻图片读取器（配合 RX 7600 XT 主引擎）

目标：LLM 主引擎在 RX 7600 XT（8GB, gfx1102）上跑 Qwen4，图片识别放在核显 Radeon 780M（gfx1103）上，且**常驻不反复加载**。两卡各干各的，互不抢显存。

## 1. GPU 编号与选卡

Strata/HIP 枚举里：

| HIP 索引 | 设备 | 适配器 LUID（Windows） |
|---|---|---|
| 0 | RX 7600 XT（gfx1102，主引擎） | `0x12a40` |
| 1 | Radeon 780M（gfx1103，图片读取器） | `0x147aa` |

App 界面按 1-based 显示为 “GPU 1 / GPU 2”；run config 的 `vision.cuda_device: 1` 对应 HIP 索引 1（即第二张卡）。上游能力来自 #408 的 `vision.cuda_device`。

## 2. 核显识别器加载失败的三个坑（逐个修复）

### 坑一：Qwen4 fit 检查选错主卡 → Load model 变灰

780M 开启后，Control 的兼容性检查把共享内存显示更大（16.4/16.9GB）的核显当成 PC 主卡，而 Qwen4 不支持 gfx1103，于是 `engine_exists=false`、按钮变灰。修复是在 `tools/strata_mcp.py` 里沿用已有的“NVIDIA 核显不可用”规则：存在可用的 AMD 独显时，把 AMD 核显标记为 unusable：

```python
if any(g.get("usable") and not g.get("uma") for g in amd):
    for g in amd:                             # an integrated Radeon beside a discrete Radeon
        if g.get("uma") and g.get("usable"):
            g["usable"], g["problem"] = False, "integrated graphics: Strata uses the discrete AMD card in this computer"
```

780M 仍可用，因为 run config 通过 `vision.cuda_device=1` 显式点名它做图片读取器。脚本化补丁：[scripts/reapply-strata-igpu-fix.ps1](../scripts/reapply-strata-igpu-fix.ps1)（同时打 `Programs\Strata\control` 和 `components\control\<active>` 两份，然后杀掉 Control 进程让 Strata 用新代码重启）。

### 坑二：UMA 只有 1GB → `GPU copy failed` 回退 CPU

BIOS 的 UMA Frame Buffer 从 1GB 改为 **2GB** 后，GPU reader 拷贝成功。核显可用的共享内存上限随 BIOS 预留变化，2GB 是当前实测可用的下限。

### 坑三：主引擎启动 HIP error 719（pinned memory）

改完 UMA 后主引擎启动报 `Hip error: 'unspecified launch failure'(719) at ...hipblaslt.cpp:468`；日志显示 pin 预算按 cap 20 GiB 注册到第 71 段被驱动拒绝（同 #3555 一类 Windows pinned-memory budget 问题）。把 `STRATA_ARENA_PIN_GIB` 从 20 降到 **8** 后引擎正常输出 `READY 204800`，所有 verify window 通过。

## 3. 常驻模式（本次改动）

默认行为是 elastic：第一张图到来才启动 reader，闲置 `elastic_idle_s` 秒后退出。改法：run config 里 `vision.elastic=false`。效果：

- reader 随模型加载一起启动（日志中出现 `loading the vision encoder ...` → own tower loaded on the GPU）；
- 之后不再因闲置退出，也没有反复 ~1.6s 加载 + ~1.2s warmup；
- 代价：常驻占用约 **1.1GB UMA**（实测进程 dedicated ~1151 MiB），在 2GB 预留内；主引擎显存不受影响。

恢复按需启停只需把 `elastic` 改回 `true`。

## 4. 验证方法（不靠日志措辞）

日志里的 `on the GPU` 只说明 reader 用了某张卡的 GPU 路径；用 Windows 计数器确认物理落点：

```powershell
(Get-Counter '\GPU Process Memory(*)\Dedicated Usage').CounterSamples |
  Where-Object { $_.InstanceName -match 'pid_16472' } | ...   # reader PID
```

- reader 进程只出现在 LUID `0x147aa`（780M）：约 1.1GB；
- 同一进程在 `0x12a40`（RX 7600 XT）：0；
- 主引擎进程全部在 `0x12a40`。

成功日志样例：

```text
strata-vision: own tower (qwen3vl_merger, 27 layers, width 1152) loaded in 1.1 s, on the GPU
strata-vision: warmed up at 289 image tokens in 1.1 s, 907 MiB of GPU memory
```

第二张图复用同一个 reader 进程，不再重新加载，端到端约 4s（含 ~16K prompt tokens），体感很快。

另一条泛化提示 `the expert cache did not make room for the image encoder (VRAM needs an engine started with --vram-elastic ...)` **不影响本方案**：它说的是主引擎所在卡的专家缓存腾挪，而 reader 在另一张卡上。

## 5. 历史对照

780M 做 vision 有过慢速记录：#7563（手机照每张约半小时）、docs/IMAGES.md 旧数据（1024×1024 约 131s）。那是别的 reader 路径；Qwen4 own-tower reader 在 2GB UMA 下本机实测为秒级，且第二次起明显更快。上游相关 issue：#5616 / #6069（Intel iGPU reader）、aenglebert 的 `vision-igpu` drop-in（Linux AMD iGPU）、#2060（Vulkan `vision.device`，未合并）。
