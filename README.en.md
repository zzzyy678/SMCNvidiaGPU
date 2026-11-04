# SMCNvidiaGPU

A VirtualSMC sensor plugin for NVIDIA GPUs. On a Hackintosh it exposes temperature, power draw, per-fan
RPM, clocks, VRAM and the PCIe link to iStat Menus and other monitoring tools.

Scripts and other tools can read the sysctls directly (none of this goes into SMC, so iStat cannot show it):

| Key | Content |
|---|---|
| `kern.nvgputemp` `nvgpupower` `nvgpufan` `nvgutil` | temperature, average power, fan RPM, utilisation |
| `kern.nvgvramused` `nvgvramtotal` | VRAM used / total (MB) |
| `kern.nvggpcclk` `nvgdramclk` `nvgpstate` | core clock, memory clock, p-state |
| `kern.nvgutilfb` `nvgutilenc` `nvgutildec` | memory-bandwidth / encoder / decoder utilisation |
| `kern.nvgutiljpg` `nvgutilofa` | JPEG / optical-flow engine utilisation |
| `kern.nvgpufanraw` `nvgpufancount` | raw RPM of the 16 fan slots, number of controllers |
| `kern.nvgpuprocpid0..4` `nvgpuprocutil0..4` `nvgpuprocraw0..4` | busiest GPU processes (pid, integer %, raw ×100) |
| `kern.nvgpudiscover` | how the driver was located (`via=property/platform`, scan result, agreement) |
| `kern.nvgpulayoutsrc` | where the layout came from: `current:<sha8>`, `table:<version>`, `disk`, `forced:<version>` |
| `kern.nvgpucmd` | 1 = issue RM control commands; 0 = RUSD only (writable, for diagnosis) |
| `kern.nvgpuvramtemp` | VRAM temperature in °C (0 when the card reports none) |
| `kern.nvgputhermstat` `nvgputhermcount` `nvgputhermraw` | driver-side thermal sensor probe |

`nvgputhermstat` is 1 when the driver accepted the thermal query and `nvgputhermcount` is the sensor count
(1 on this GB203: the GPU sensor only).

It is injected by OpenCore (`EFI/OC/Kexts/SMCNvidiaGPU.kext`), never patches the NVIDIA driver, and needs
no background process — all collection happens inside the kext, on the kernel side.

Chinese version: [README.md](README.md)

## Data sources

| Data | Source |
|---|---|
| Temperature | RM `THERMAL_SYSTEM_EXECUTE_V2` |
| VRAM temperature | RUSD `temperatures[MEMORY]` (GDDR7 on GB203, 15–20 °C above the core) |
| Core / memory / NVD clocks | RM `CLK_DOMAINS` |
| Utilisation and engine load | RM `UTIL_V2` |
| P-state | RM `PERF` query |
| VRAM used / total | RUSD |
| Average power, instant power, TGP, power limit | RUSD |
| Per-fan RPM | RUSD `fanCoolerStatus.rpmCurr[]` |
| Throttle reasons, ECC, BAR1 | RUSD (when the firmware fills them) |
| PCIe generation | RUSD |
| PCIe width | `IOPCIExpressLinkStatus` |

RUSD is shared memory maintained by the GSP firmware; only the driver can create it, so the kext creates and
reads it from the kernel side through the driver's own entry points. The RM control commands are issued by
the kext through the driver's internal client.

Two values are not available: **voltage** (`osGetGpuRailVoltage` and its siblings in the driver return
`0x56`) and the **VBIOS version** (the card ROM is not decoded).

## Menu bar app

The menu bar shows temperature, utilization and VRAM on one line and clocks and power on the other; left click
shows readings (including the busiest GPU processes), right click holds copy, refresh, start at login, menu bar
contents and language.

![Menu bar app](screenshots/menu-en-2.6.png)

![Menu bar](screenshots/menubar.png) ![Menu bar fans](screenshots/menubar-fans.png)

- Power & temperature carries **core** and **VRAM** temperature side by side, both colour-coded as they heat
  up (core 60/75 °C, VRAM 80/92 °C — GDDR7 idles in the low 60s); the VRAM row hides itself when the card
  reports none;
- Fan rotors are drawn per controller at the real speed and are **off by default** (right-click → Menu bar → Fans);
- Fans wired in parallel share one reading; a stopped controller keeps its row, marked "stopped";
- Laptops whose card reports no fan fall back to the system SMC fans; desktop cards never do;
- A separate **Metal support** row under the header shows the Metal device version (e.g. `Metal 4`);
- The next row, **CUDA**, shows the version System Information reports (e.g. `12.9 (compatibility
  interface)`) and opens a submenu with the device name, backend, compute capability, SM count, CUDA
  cores, memory, block limits, warp size, shared memory and ECC; the row and its submenu disappear when no CUDA driver
  is installed, and with more than one card the submenu gets one block per GPU;
- Temperatures follow the system setting (System Settings → General → Language & Region → Temperature),
  so Celsius and Fahrenheit switch automatically;
- With more than one card the CUDA submenu splits into `GPU 0` / `GPU 1` blocks (only ever exercised on
  a single-card machine so far); the sensor rows (temperature, power, fans, VRAM, clocks) still describe
  the one GPU the kext bound, and follow multi-GPU once the kext builds a RUSD block per card;
- The `Engines` row carries all five engines (FB / enc / dec / JPG / OFA); when the driver clamps the power
  limit the row reads `effective ← requested`, and on laptops with the driver's power budget (`nvrmtgp=1`)
  a `Power budget` row says whether it follows the mains or the battery.

## Tested on

RTX 5080 (GB203), macOS 26.7.1. The driver comes from
[nullmoth/nvidia-macos-driver](https://github.com/nullmoth/nvidia-macos-driver); the fork chain is
nullmoth → [HighDelay](https://github.com/HighDelay/nvidia-macos-driver) →
[GeekAudio](https://github.com/GeekAudio/nvidia-macos-driver).

Tested: upstream 3.1 (NVIDIA 620.70.06); the 3.0.4 – 3.0.5 and 3.2 nvk builds that HighDelay and GeekAudio
keep in sync (several builds, versions aligned across both repos); and GeekAudio's earlier
[2.8.1 rc3](https://github.com/GeekAudio/nvidia-macos-driver/releases/tag/v2.8.1-geekaudio.1-rc3) (with the #479
telemetry). Every build had its signatures checked byte-for-byte before getting a table.

## Compatibility

macOS 27 is not supported yet: everything is verified on macOS 15 and 26 only, and on 27 the kext may fail to load or read nothing.

Driver builds tested on an RTX 5080 (GB203) with the
[NullMoth driver](https://github.com/nullmoth/nvidia-macos-driver):

| Driver | Status | Binding table |
|---|---|---|
| 2.5.4 – 3.2 | ✅ | 16 built in, matched by binary |
| anything else | automatic | layout read from disk (on by default); refused if it cannot be decoded |

That range covers upstream 2.6.x / 2.7.x / 2.8 / 2.8.1 / 2.9 / 3.0 / 3.1 / 3.2, plus the 3.0.4 – 3.0.5 and 3.2
nvk builds that HighDelay and GeekAudio keep in sync and GeekAudio's earlier 2.8.1 rc3 (#479 telemetry, relinked)
— each has its own table and is matched automatically.

Upstream 2.8.1 keeps the exact code layout of 2.8 (every entry signature is byte-identical), so both share
one table. [GeekAudio v2.8.1-geekaudio.1-rc3](https://github.com/GeekAudio/nvidia-macos-driver/releases/tag/v2.8.1-geekaudio.1-rc3)
adds the #479 telemetry and is relinked, hence its own table. A build that matches nothing is refused rather
than mis-called.

Driver **2.7.2 and later** no longer publish the kernel address as a `phys-for-va` property (any process could read it).
From kext **1.8** on the address comes from the `nvDisplayPointers` platform function the driver offers to
kernel clients, with two fallbacks. Kext 1.7 and older cannot locate the driver on 2.7.2, so every sensor
stays empty (it does not crash and never calls the wrong address).

### Relationship to the NVIDIA driver

An open pull request adds power, clock and fan sampling to NVRM itself
([nullmoth/nvidia-macos-driver#479](https://github.com/nullmoth/nvidia-macos-driver/pull/479)); its sensor
selection and monitoring key names follow this project (MIT, credited in that repository's `NOTICE` and
`licenses/`).

The two do not conflict and do different jobs: the driver-side path mainly writes IORegistry
`PerformanceStatistics`; temperature and per-fan RPM still reach iStat Menus through this kext's SMC keys
(`TG0D`/`TG0P`/`TG0d`, `F2Ac`/`F3Ac`), and the menu bar app reads the `kern.nvgpu*` sysctls this kext publishes.

Driver builds carrying the #479 telemetry (currently the GeekAudio branch) publish their own GPU fan SMC keys,
appended after the existing inventory (`FNum` 7→9, `F7Ac`/`F8Ac` here). When that property is present this kext
reports 0 on the slots it adopted (`F2Ac`/`F3Ac`) so fan lists do not show the GPU twice.

Please open an issue in this repository and include the output of `sysctl kern.nvgpustate`,
`./build/nvstat all`, plus your macOS and NVIDIA driver versions.

### Experimental options and the readings

Three of driver 2.9's experimental features change what this tool shows, and that is expected:

- `nvrmaspm=1` (idle link power saving) and `nvrtd3=1` (GPU deep sleep) drop the PCIe link to Gen1 and the
  power draw to single digits while idle; the menu shows the **current** link and the **current** draw, and
  both return as soon as there is work.
- `nvrmtgp=1` (laptop power budget) adjusts the power limit with the power source: the limit row then reads
  `effective ← requested` and a `Power budget` row says whether it follows the mains or the battery.
- On AMD desktops 1401 also installs SMCSuperIO and the VirtualSMC sensor plugins, which own the **motherboard**
  fans. The GPU fans stay on this kext's `F2Ac`/`F3Ac`, and when the driver publishes its own fan keys this kext
  steps aside, so nothing is listed twice.

## Install

1. Copy `SMCNvidiaGPU.kext` into `EFI/OC/Kexts/`.
2. Add it to `Kernel > Add` in `config.plist` (OCAT or ProperTree will do).
3. Reboot.

From the repository, the script can do it for you (it mounts the ESP, edits `config.plist` and cleans up old
files):

```bash
sudo ./install.sh
./app/install.sh           # menu bar app into ~/Applications, no sudo needed
sudo shutdown -r now
```

Uninstall with `sudo ./install.sh --uninstall`. If the machine no longer boots, add `nvsensoff=1` to
boot-args.

Driver updates change the kernel offsets. The kext ships tables for 2.5.4 – 3.1, so a matching build binds
straight away; a build with no table is decoded from disk at boot (see `nvsmcauto` below), which means a driver
update usually needs neither a rebuild nor a new kext. Only when both the tables and that disk pass fail do you
need to regenerate the table from the installed NVRM:

```bash
NVRM=/Library/Extensions/NVRM.kext/Contents/MacOS/NVRM ./kext/build.sh
```

`nvsmcforce=1` remains as an emergency fallback: it binds anyway, skipping the signature check (wrong addresses
can panic the kernel). Building needs the VirtualSMC and Lilu sources:

```bash
VSMCDIR=/path/to/VirtualSMC LILUDIR=/path/to/Lilu/Lilu kext/build.sh              # release
MODE=debug VSMCDIR=/path/to/VirtualSMC LILUDIR=/path/to/Lilu/Lilu kext/build.sh  # debug
```

## Boot arguments

Add these to OpenCore's `boot-args`:

- `nvsmcforce=1`: bind even when no signature matches after a driver update — the entry checks are skipped and
  the closest table is picked by its anchor. Wrong addresses can panic the kernel, so it is a last resort.
- `nvsmcauto=0`: turn the disk-side auto-detect off and rely on built-in tables only. It is on by default:
  when no built-in table matches the driver, the kext reads `NVRM`'s symbol table and `OBJGPU` field offsets
  from `/Library/Extensions/NVRM.kext` (then `/System/Library/Extensions/NVRM.kext`) at boot, and binds only
  if every function prologue and every instruction a field offset was decoded from still match the loaded
  code. Built-in tables always win; nothing is read from disk unless no table matches.
- `nvrmpath=/absolute/path/NVRM`: use with the disk-side auto-detect (on by default) when the driver lives elsewhere (for example an
  EFI-injected copy): put the same `NVRM` binary on the system volume and point at it. A file that differs
  from the loaded driver is refused.
- `nvsensoff=1`: the kext loads but never touches the driver.

## Verify

```bash
sysctl kern.nvgpustate kern.nvgputemp kern.nvgpupower kern.nvgpufan
sysctl kern.nvgpupciegen kern.nvgpupciewidth
./build/nvstat all
```

- `waiting for the NVRM service` in `kern.nvgpustate`: the driver is not up.
- `does not match`: check `kern.nvgpulayoutsrc` first — `none` means neither the tables nor the disk pass
  worked; point `nvrmpath=/path/to/NVRM` at the driver, or bind with `nvsmcforce=1` for the moment.
- `kern.nvgpurusddump` dumps the whole RUSD block in hex, which is how undecoded fields are found.

## What is exposed

### nvidia-smi compatible command

The menu bar app already carries `nvidia-smi`: right-click → "Install nvidia-smi command".
Nothing else to download (native C, no Python). To use it without installing:

```sh
/Applications/SMCNvidiaGPUStatus.app/Contents/MacOS/SMCNvidiaGPUStatus --nvidia-smi -q
```

`nvidia-smi`, `-L`, `-q`, `-V`, `--query-gpu=... --format=csv,noheader`, `dmon` and `pmon` all work,
sourced from this kext's sysctls (falling back to NVAccel's `PerformanceStatistics`). Fields NVK cannot
provide (per-process memory, a real UUID, MIG, persistence mode) read `N/A` rather than being invented.

Without a CUDA driver installed, the `CUDA` row and its submenu are hidden entirely; the command still
works — `CUDA Version` and the `cuda_version` field simply read `N/A`.

If you want only the command, the source lives in `tools/nvidia-smi/`; `sudo ./install.sh` builds and
installs it to `/usr/local/bin/nvidia-smi`.

SMC keys:

| Key | Content |
|---|---|
| `TG0D` `TG0P` `TG0d` `TG0p` | GPU temperature (sp78) |
| `F2Ac` `F3Ac` | GPU fan 1/2 RPM (fpe2) |
| `F2Mn` `F2Mx` `F3Mn` `F3Mx` | RPM limits |
| `F2ID` `F3ID` | Fan names (ch8*) |

The GPU accelerator node's `PerformanceStatistics` also carries `Core Clock(MHz)`, `Memory Clock(MHz)`,
`Device Utilization %`, `Fan Speed(RPM)`, `Fan Speed(%)`, `Total Power(W)`, `vramUsedBytes` and the other
keys iStat Menus reads.

iStat Menus shows one extra fan row in percentage form in its GPU panel, because the percentage key is
treated as a separate record; its CPU panel fan reading depends on that key, so it stays. Both clock rows
are titled with the GPU name — the first is the core clock, the second the memory clock.

## License

MIT, see [LICENSE](LICENSE). RUSD structures and the PCIe bit fields come from
[NVIDIA open-gpu-kernel-modules](https://github.com/NVIDIA/open-gpu-kernel-modules) (MIT).

## Acknowledgements

This project builds on other people's work:

- [VirtualSMC](https://github.com/acidanthera/VirtualSMC) and [Lilu](https://github.com/acidanthera/Lilu)
  for the plugin SDK and the kext infrastructure;
- [OpenCore](https://github.com/acidanthera/OpenCorePkg), which lets a third-party kext load before NVRM;
- [NVIDIA open-gpu-kernel-modules](https://github.com/NVIDIA/open-gpu-kernel-modules) for the RUSD shared
  memory layout (`cl00de.h`) and the PCIe bit fields — without that public source this would have been
  guesswork;
- [nullmoth/nvidia-macos-driver](https://github.com/nullmoth/nvidia-macos-driver), the NVRM build used here and
  the source of every offset and machine-code signature in the binding table;
- [iStat Menus](https://bjango.com/mac/istatmenus/), whose keys and display rules defined what this plugin
  had to publish.
- [Druboo666](https://github.com/Druboo666/SMCNvidiaGPU): the runtime resolver (`kext/nvrm_runtime.h`) and
  `tools/test` behind `nvsmcauto` come from their implementation; this repository only adds the switch and docs.

Special thanks to [Cheng-02](https://github.com/Cheng-02), who contributed the driver 2.8 binding table
(PR #1); it was verified byte for byte here and merged into the fallback tables.

And everyone who has wrestled with graphics and sensors on a Hackintosh — the old forum threads and notes
saved a lot of time.
