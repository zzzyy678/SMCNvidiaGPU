# nvidia-smi（macOS / NVK 版）

macOS 上没有 NVIDIA 官方驱动，也没有可执行的 Linux `nvidia-smi`。这个工具用
IOKit + SMCNvidiaGPU kext 的 sysctl 读取本机 NVK 栈的实时数据，输出**尽量贴近
Linux nvidia-smi** 的表格、`-q` 分节、query 接口和 `dmon`/`pmon` 采样视图。

它是本仓库的一部分（MIT，与 kext、菜单栏程序同一许可），**原生 C 实现**，只链接
系统框架，不需要 Python 或任何第三方运行时。

## 两种用法

1. 装了菜单栏程序的话，命令已经打进 app 包里：
   右键菜单 →「安装 nvidia-smi 命令」，或在终端执行

   ```sh
   /Applications/SMCNvidiaGPUStatus.app/Contents/MacOS/SMCNvidiaGPUStatus --install-nvidia-smi
   ```

   也可以不安装直接用：

   ```sh
   /Applications/SMCNvidiaGPUStatus.app/Contents/MacOS/SMCNvidiaGPUStatus --nvidia-smi -q
   ```

2. 只要命令、不要 app：在本目录 `sudo ./install.sh`（会现编译再装到
   `/usr/local/bin/nvidia-smi`）。

## 数据来源

- GPU 身份：IOKit 的 `IOPCIDevice`（名称、`pcidebug` 总线号、`VRAM,totalsize`）；
- 实时数据：kext 的 `kern.nvg*` sysctl（温度、功耗、风扇、利用率、显存、频率、
  P-State、PCIe、ECC、降频原因、per-process 利用率）；
- kext 没加载时回退到 NVAccel 的 `IOAccelerator/PerformanceStatistics`；
- 驱动版本：`/Library/NullMoth/driver-version`；
- CUDA 版本：`dlopen` `libcuda.dylib` 取 `cuDriverGetVersion`；机器上没装 CUDA 时
  这一项是 `N/A`，其余字段不受影响。

## 用法

```sh
nvidia-smi                                    # 表格 + 进程
nvidia-smi -L                                 # GPU 列表
nvidia-smi -q                                 # 详细分节
nvidia-smi --query-gpu=name,temperature.gpu,power.draw,utilization.gpu --format=csv,noheader
nvidia-smi --query-compute-apps=pid,process_name --format=csv,noheader
nvidia-smi dmon -d 2 -c 10                    # 采样
nvidia-smi pmon -d 2                          # 按进程采样
nvidia-smi -V                                 # 版本
```

`--query-gpu` 支持：`name`、`driver_version`、`cuda_version`、`vbios_version`、
`memory.total/used/free`、`utilization.gpu/memory/encoder/decoder/jpeg/ofa`、
`temperature.gpu/memory`、`fan.speed`、`fan.speed.rpm`、`power.draw`、
`power.draw.instant`、`power.draw.module`、`power.limit`、`tgp`、
`clocks.current.graphics/memory/sm`、`pstate`、`pci.bus_id`、`pcie.link.gen.current`、
`pcie.link.width.current/max`、`ecc.errors.corrected/uncorrected`、
`throttle.reasons`、`compute_mode`、`index`。

## 与 Linux 版的差异

- **没有 per-process 显存**：NVK 的 RUSD 样本只带 PID 和利用率，进程行的
  GPU Memory 固定 `N/A`；
- **UUID / 序列号 / MIG / Persistence Mode / Compute Mode** 在 NVK 上没有对应数据，
  显示 `N/A`，不编造；
- `GR%` 是最近 5 个 RUSD procUtil 样本的峰值（随 kext 轮询，500 ms 一个），
  不是瞬时值；
- 显存总量取 `VRAM,totalsize`（16303 MiB），kext 报的 `nvgvramtotal`（15879 MiB）
  是 NVK 能用到的部分，两者差值是驱动预留。

## 示例

```
Sun Dec  6 03:04:00 2026
+-----------------------------------------------------------------------------------------+
| NVIDIA-SMI 1.2 (NVK)               Driver Version: 3.2           CUDA Version: 12.9     |
|-----------------------------------------+------------------------+----------------------|
| GPU  Name                 Persistence-M | Bus-Id          Disp.A | Volatile Uncorr. ECC |
| Fan  Temp   Perf          Pwr:Usage/Cap |           Memory-Usage | GPU-Util  Compute M. |
|=========================================+========================+======================|
|   0  NVIDIA GeForce RTX 5080        Off |   00000000:01:00.0  On | N/A                  |
| 31%   48C   P1     66W / 360W           |   3535MiB /  16303MiB  |   91%      Default   |
+-----------------------------------------+------------------------+----------------------+
```
