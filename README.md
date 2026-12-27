# HakiOS iOS 16.5 for Samsung Galaxy S20 FE 4G (`r8q`)

Port of [HakiOS `legacy-hackios`](https://github.com/oosexgang/hakios-xnu-kernel/tree/legacy-hackios) (**iOS 16.5**, `xnu-8796.121.2`) to the **Samsung Galaxy S20 FE 4G (`r8q`, Qualcomm Snapdragon 865 `SM8250`, Adreno 650 `0x06050002`, 6/8 GB RAM)**.

No Apple or Qualcomm proprietary files (IPSWs, firmware, DeviceTree binaries) are stored in this repository.

## Hardware Target (`r8q` / `SM8250`)
- **SoC**: Qualcomm Snapdragon 865 (`SM8250` / `kona`)
- **GPU**: Adreno 650 (`0x06050002`, 1152 KB GMEM, up to 587 MHz) + Mesa `freedreno` OpenGL ES (`EAGL`)
- **Display**: Samsung `S6E3FC3` 1080×2400 AMOLED (`cont_splash_region@9c000000`) with SM8250 DPU 6.0 atomic multi-SSPP zero-copy hardware page-flipping (`0x9C000000` ↔ `0x9CA00000`, Write-Combine, 0% tearing), SM8250 DSI0 CMD DMA (`0x0ae94000`) brightness (`DCS 0x51` + `AppleARMBacklight` + `backlight-calibration-parameters` `2..500` nits), and AMOLED sleep/wake (`DCS 0x28`/`0x29`)
- **Touchscreen**: STMicroelectronics `FTS5CU56A` (`stm,fts_touch`, I2C `0x49`) or Zinitix `ZT7650` (I2C `0x20`) depending on the unit; same GPIOs (SDA=GPIO12, SCL=GPIO13, INT=GPIO15, LDO=GPIO92). `apply_r8q_ios16.py` installs the Zinitix driver by default; set `R8Q_TOUCH=stm_fts` for STM units.
- **Buttons & Power**: PM8150 Power (`0x008`), PM8150L Volume Up (`0x4c2`), clean Slide-to-Power-Off (`PSCI_SYSTEM_OFF` `0x84000008` after flushing `/private/var`)
- **Storage & Persistence**: UFS `ufshc@1d84000` installed directly on the stock **`userdata`** partition (`root_apfs=ufs_userdata`, **zero GPT repartitioning required**, works automatically on both 128 GB and 256 GB `r8q` models). Native UFS `WRITE(10)` block-backed persistent `/private/var` via `diskfs=1` (with 24 MiB node + 6 MiB dirent checkpoint buffers so installed apps, settings, and TrollStore data persist across reboots).
- **Wi-Fi**: Qualcomm QCA6390 (`ath11k` PCIe)
- **Battery**: Maxim `MAX77705` fuel gauge (`0x36`) & 2A fast charger (`0x69`) with periodic `WDTCLR` watchdog pet over bit-banged I2C (GPIO 28/29)
- **Haptics**: Samsung `LINEAR_0832RC` LRA driven by `MAX77705` haptic H-bridge (`0x66`, `pm8150a_l10` / `ldoc10` 3.2V via RPMh VRM) + SM8250 `GCC_GP2` PWM (`0x00165000` → `gpio137`, `M=3`, `N=137` ≈ 164 Hz) via `/dev/hakios-haptic` (`haptic=5`)
- **Audio**: SM8250 ADSP (`pil_adsp_region@8a700000`, 44 MB) + APR + SMMU + `PRI_TDM_RX_0` (`gpio138` BCLK / `gpio141` FSYNC / `gpio140` DOUT, 4×32-bit 6.144 MHz) + Dual Cirrus Logic `CS35L41` Rev A0 smart amplifiers (`0x40` bottom/right, `0x41` top/left, bit-banged I2C GPIO 60/61, resets GPIO 69/75)
- **Jailbreak / Package Manager**: Procursus rootless bootstrap + Sileo 2.5.1 (optional read-only 128 MiB `jb.apfs` placed in the last 128 MiB of `userdata`, symlinked at `/private/var/jb` across persistent `diskfs`)

---

## Installation Guide (Using Stock `userdata` — No Repartitioning!)

> **Warning**: Installing directly onto `userdata` **wipes Android's `/data` partition** (apps, photos, and settings). Back up your data and your stock `boot.img` before proceeding! You can return to Android at any time by formatting `/data` in TWRP and flashing your backed-up stock `boot.img`.

### Prerequisites
- Samsung Galaxy S20 FE 4G (`r8q`, SM-G780G / Snapdragon 865) with **unlocked bootloader** and **TWRP** installed.
- Linux or WSL2 build environment with `legacy-hackios` dependencies.
- Official Apple **iPhone X iOS 16.5 (`20F66`)** IPSW (fetched via `legacy-hackios` `sysimage/fetch.sh`).

### 1. Back Up Stock `boot.img` & Pull Your Phone's Firmware (in TWRP)
Boot into TWRP and pull your phone's own vendor firmware (never redistributed):
```bash
# Back up stock boot image so you can always revert to Android
adb shell "dd if=/dev/block/by-name/boot of=/tmp/stock_boot.img bs=4M"
adb pull /tmp/stock_boot.img ./stock_boot.img

# Mount vendor & apnhlos in TWRP to extract your device's firmware
adb shell "mkdir -p /tmp/apnhlos && mount -o ro /dev/block/by-name/apnhlos /tmp/apnhlos; mount /vendor 2>/dev/null"
```
Copy these files from your phone into your `legacy-hackios` checkout:
- `fw-gpu/`: `a650_gmu.bin`, `a650_sqe.fw`, `a650_zap.mdt`, `a650_zap.b00`, `a650_zap.b01`, `a650_zap.b02` (from `/tmp/apnhlos/image/` or `/vendor/firmware/`)
- `fw-wifi/`: `amss20.bin` (renamed to `amss.bin`), `m3.bin`, `bdwlan.elf`, `regdb.bin` (from `/vendor/firmware/qca6390/`)
- `fw-audio/`: `adsp.mdt`, `adsp.b02`..`adsp.b36` (from `/tmp/apnhlos/image/`)

### 2. Clone & Patch `legacy-hackios`
```bash
git clone -b legacy-hackios https://github.com/oosexgang/hakios-xnu-kernel legacy-hackios
git clone https://github.com/LeSteakDePoulet/hakios-r8q-ios16
python3 hakios-r8q-ios16/apply_r8q_ios16.py ./legacy-hackios
# For a unit with the STM FTS5CU56A touchscreen instead of Zinitix ZT7650:
# R8Q_TOUCH=stm_fts python3 hakios-r8q-ios16/apply_r8q_ios16.py ./legacy-hackios
```

### 3. Build Kernel, Loader, and iOS 16.5 Images
```bash
cd legacy-hackios
# Fetch & extract iOS 16.5 rootfs + cryptexes
./sysimage/fetch.sh

# Build XNU kernel and xnuloader
./xnu-build.sh -j$(nproc) -k
./xnuloader/build.sh

# Build userland (root.apfs, flashboot.apfs, and system.apfs)
(cd userland && REST=1 GL=1 FLASHBOOT=1 CRYPTEXES=flash ./build.sh)
(cd userland && GL=1 ./build.sh)
```

### 4. Flash iOS 16.5 onto `userdata` (in TWRP)
1. Assemble the combined APFS + cryptexes image (`system.apfs` + OS cryptex + App cryptex) using `tools/darwin-write.py` (or `cat` at the standard block offsets `0`, `1374208`, `2034176`) and stream it to `/dev/block/by-name/userdata`:
   ```bash
   # Example: write combined iOS 16.5 image to stock userdata (no GPT changes!)
   adb push darwin16.img /tmp/darwin16.img
   adb shell "dd if=/tmp/darwin16.img of=/dev/block/by-name/userdata bs=4M conv=fsync && rm -f /tmp/darwin16.img"
   ```
   *(Optional)* If you built `jb.apfs` (Procursus + Sileo), write it into the last 128 MiB of `userdata` (`seek = userdata_total_4k_blocks - 32768`).

2. Pack the payload and UEFI boot image (`Mu-r8q-ios16.img`, uncompressed payload must stay under 64 MiB):
   ```bash
   python3 xnuloader/mkpayload.py \
     -o r8q-ios16.payload \
     loader=xnuloader/loader.efi \
     kernel=xnu-src/xnu-8796.121.2/BUILD/obj/DEVELOPMENT_ARM64_BCM2837/mach.development.bcm2837 \
     ramdisk=userland/root.apfs \
     flashboot=userland/flashboot.apfs \
     --cmdline "bootcpu=7 ufs=2 ufs_native=1 ufs_write=1 root_apfs=ufs_userdata diskfs=1 touchscreen=1 buttons=1 battery=1 wifi=1 wifi_mac=02:11:22:33:44:55 gpu=1 cpufreq=1 cpus=7 adsp=1 sound=4 sound_below=48 sound_gain=0 haptic=5 rd=md0 debug=0x8 serial=3"
   ```
   Pack `BootShim.bin + SILICIUM_UEFI.fd + r8q-ios16.payload` (gzip) + `r8q.dtb` into an AVB-signed 64 MiB `boot.img`, flash it in TWRP, and reboot:
   ```bash
   adb push Mu-r8q-ios16.img /tmp/boot.img
   adb shell "dd if=/tmp/boot.img of=/dev/block/by-name/boot bs=4M conv=fsync && rm -f /tmp/boot.img && twrp reboot system"
   ```

### 5. Reverting Back to Android
1. Boot into TWRP (hold **Volume Up + Power** with USB plugged in).
2. Flash your backed-up stock boot image:
   ```bash
   adb push stock_boot.img /tmp/stock_boot.img
   adb shell "dd if=/tmp/stock_boot.img of=/dev/block/by-name/boot bs=4M conv=fsync && rm -f /tmp/stock_boot.img"
   ```
3. In TWRP, choose **Wipe → Format Data** (type `yes`) and reboot to System.

### 8 GB RAM (8/256 GB units)
`apply_r8q_ios16.py` moves the XNU payload to `0xA8000000` (reservation `0xA8000000–0xAC000000`) and raises `MAX_MEM_SIZE` to 8 GiB, so the runtime window becomes `0xC0000000–0x280000000` = **7168 MiB (7.0 GiB)** instead of 6144 MiB. The matching Mu-Silicium UEFI patch reserves the same region (`XNU_PAYLOAD_BASE 0xA8000000` in `XnuLoader.h` and `MemoryMapLib.c`) and `BootShim.bin` must be built with `-DPAYLOAD_BASE=0xA8000000`; the loader writes its diagnostics to the GPT `logdump` partition.
