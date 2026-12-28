# HakiOS iOS 16.5 for Samsung Galaxy S20 FE 4G (`r8q`)

Port of [HakiOS `legacy-hackios`](https://github.com/oosexgang/hakios-xnu-kernel/tree/legacy-hackios) (**iOS 16.5**, `xnu-8796.121.2`) to the **Samsung Galaxy S20 FE 4G (`r8q`, Qualcomm Snapdragon 865 `SM8250`, Adreno 650 `0x06050002`, 6/8 GB RAM)**.

No Apple or Qualcomm proprietary files (IPSWs, firmware, DeviceTree binaries) are stored in this repository.

## Hardware Target (`r8q` / `SM8250`)
- **SoC**: Qualcomm Snapdragon 865 (`SM8250` / `kona`)
- **GPU**: Adreno 650 (`0x06050002`, 1152 KB GMEM, up to 587 MHz) + Mesa `freedreno` OpenGL ES (`EAGL`)
- **Display**: Samsung `S6E3FC3` 1080×2400 AMOLED (`cont_splash_region@9c000000`) with SM8250 DPU 6.0 atomic multi-SSPP zero-copy hardware page-flipping (`0x9C000000` ↔ `0x9CA00000`, Write-Combine, 0% tearing), SM8250 DSI0 CMD DMA (`0x0ae94000`) brightness (`DCS 0x51` + `AppleARMBacklight` + `backlight-calibration-parameters` `2..500` nits), and AMOLED sleep/wake (`DCS 0x28`/`0x29`)
- **Touchscreen**: STMicroelectronics `FTS5CU56A` (`stm,fts_touch`, I2C `0x49`) or Zinitix `ZT7650` (I2C `0x20`) depending on the unit; same GPIOs (SDA=GPIO12, SCL=GPIO13, INT=GPIO15, LDO=GPIO92). `apply_r8q_ios16.py` installs the Zinitix driver by default; set `R8Q_TOUCH=stm_fts` for STM units.
- **Buttons & Power**: PM8150 Power (`0x008`), PM8150L Volume Up (`0x4c2`), clean Slide-to-Power-Off (`PSCI_SYSTEM_OFF` `0x84000008` after flushing `/private/var`)
- **Storage & Persistence**: UFS `ufshc@1d84000` uses a dedicated **`hakios`** partition (`root_apfs=ufs_hakios`, `/dev/rufs_hakios`) placed at the start of the original `userdata`. Android keeps the remaining `userdata` partition (~162 GiB with the default 64 GiB `hakios`), so Android and HakiOS can coexist on one device. Native UFS `WRITE(10)` block-backed persistent `/private/var` via `diskfs=1` (with 24 MiB node + 6 MiB dirent checkpoint buffers so installed apps, settings, and TrollStore data persist across reboots).
- **Wi-Fi**: Qualcomm QCA6390 (`ath11k` PCIe)
- **Battery**: Maxim `MAX77705` fuel gauge (`0x36`) & 2A fast charger (`0x69`) with periodic `WDTCLR` watchdog pet over bit-banged I2C (GPIO 28/29)
- **Haptics**: Samsung `LINEAR_0832RC` LRA driven by `MAX77705` haptic H-bridge (`0x66`, `pm8150a_l10` / `ldoc10` 3.2V via RPMh VRM) + SM8250 `GCC_GP2` PWM (`0x00165000` → `gpio137`, `M=3`, `N=137` ≈ 164 Hz) via `/dev/hakios-haptic` (`haptic=5`)
- **Audio**: SM8250 ADSP (`pil_adsp_region@8a700000`, 44 MB) + APR + SMMU + `PRI_TDM_RX_0` (`gpio138` BCLK / `gpio141` FSYNC / `gpio140` DOUT, 4×32-bit 6.144 MHz) + Dual Cirrus Logic `CS35L41` Rev A0 smart amplifiers (`0x40` bottom/right, `0x41` top/left, bit-banged I2C GPIO 60/61, resets GPIO 69/75)
- **Jailbreak / Package Manager**: Procursus rootless bootstrap + Sileo 2.5.1 (optional read-only 128 MiB `jb.apfs` placed in the last 128 MiB of `hakios`, symlinked at `/private/var/jb` across persistent `diskfs`)

---

## Dualboot Partition Layout

On the 256 GB `r8q` (4096-byte sectors, 238.26 GiB total), the stock GPT has `userdata` at LBA `3116288..62458874` (226.37 GiB). `mkgpt_dualboot.py` shrinks `userdata` **from the front** to create a dedicated `hakios` partition:

| Partition | Default size | LBA range (default) | GPT type |
|---|---:|---|---|
| `hakios` | 64 GiB | `3116288..19893503` | Apple APFS `7c3457ef-0000-11aa-aa11-00306543ecac` |
| `userdata` | ~162.37 GiB | `19893504..62458874` | original Samsung userdata type/unique GUID preserved |

`hakios` starts at the same LBA where `userdata` started, so an existing HakiOS installation (`darwin16.img` at offset 0, persistent var store at 8–12 GiB) stays at the same absolute disk offsets and does **not** need to be reflashed. Only the tail `userdata` is new and must be formatted once for Android. Other sizes (16–64 GiB) are supported; the default is 64 GiB.

The dualboot helper (`dualboot_r8q.sh`) and GPT builder (`mkgpt_dualboot.py`) generate both a primary GPT (LBA 0..5) and a backup GPT (last 5 LBAs) with valid CRCs, preserving the protective MBR and all entries 0..34.

> **Keep your existing OrangeFox recovery. Do not flash TWRP.**
> All recovery-side operations below (GPT backup/write, formatting, flashing images) run through `adb` while booted into OrangeFox.

---

## Installation Guide

> **Warning**: Converting to dualboot rewrites the GPT and **formats Android `userdata` once** (apps, photos, settings are lost). Back up your data, your stock `boot.img`, and the original GPT first. You can switch between Android and HakiOS later without formatting again by flashing the matching `boot` image.

### Prerequisites
- Samsung Galaxy S20 FE 4G (`r8q`, SM-G780G / SM-G781B / Snapdragon 865) with **unlocked bootloader** and **OrangeFox recovery** already installed.
- Linux or WSL2 build environment with `legacy-hackios` dependencies.
- Official Apple **iPhone X iOS 16.5 (`20F66`)** IPSW (fetched via `legacy-hackios` `sysimage/fetch.sh`).
- `adb`, `python3`, `mkbootimg.py`, and `avbtool` (from `Mu-Silicium` / Android tools).

### 1. Back Up Stock `boot.img`, GPT, and Pull Firmware (in OrangeFox)
```bash
# Back up stock boot image so you can always return to Android
adb shell "dd if=/dev/block/by-name/boot of=/tmp/stock_boot.img bs=4M"
adb pull /tmp/stock_boot.img ./stock_boot.img

# Back up the original GPT and pull your phone's firmware
cd hakios-r8q-ios16
bash dualboot_r8q.sh backup
adb shell "mkdir -p /tmp/apnhlos && mount -o ro /dev/block/by-name/apnhlos /tmp/apnhlos; mount /vendor 2>/dev/null"
```
Copy these files from your phone into `legacy-hackios`:
- `fw-gpu/`: `a650_gmu.bin`, `a650_sqe.fw`, `a650_zap.mdt`, `a650_zap.b00`, `a650_zap.b01`, `a650_zap.b02`
- `fw-wifi/`: `amss20.bin` (rename to `amss.bin`), `m3.bin`, `bdwlan.elf`, `regdb.bin`
- `fw-audio/`: `adsp.mdt`, `adsp.b02`..`adsp.b36`

### 2. Clone & Patch `legacy-hackios`
```bash
git clone -b legacy-hackios https://github.com/MFH1608/hakios-xnu-kernel legacy-hackios
git clone https://github.com/MFH1608/hakios-r8q-ios16 hakios-r8q-ios16

# Fresh XNU tree + HakiOS overlay (skip xnu/apply.sh if xnu-src already exists)
(cd legacy-hackios && xnu/apply.sh && xnu-deps/setup.sh)
python3 hakios-r8q-ios16/apply_r8q_ios16.py ./legacy-hackios
# For a unit with the STM FTS5CU56A touchscreen instead of Zinitix ZT7650:
# R8Q_TOUCH=stm_fts python3 hakios-r8q-ios16/apply_r8q_ios16.py ./legacy-hackios
```
The patch targets the dedicated `hakios` partition in `xnuloader/loader.c`, `bsd/dev/hakios.ufs.c`, and `userland/src/var_store.c` (`/dev/rufs_hakios`, `root_apfs=ufs_hakios`).

### 3. Build Kernel, Loader, and iOS 16.5 Images
```bash
cd legacy-hackios
./sysimage/fetch.sh
./xnu-build.sh -j$(nproc) -k          # expect check_all_exports error after the kernel links
./xnuloader/build.sh

# First build: FLASHBOOT image (full job list + GL)
(cd userland && REST=1 GL=1 FLASHBOOT=1 CRYPTEXES=flash ./build.sh)
cp userland/root.apfs userland/root.flash.apfs

# Optional second build for RAM-boot root.apfs; do NOT use its root.apfs for flash boot
(cd userland && GL=1 ./build.sh)
```
Assemble the iOS 16.5 flash image:
```bash
cat userland/system.apfs sysimage/cryptex-os.dmg sysimage/cryptex-app.dmg > userland/darwin16.img
```
Expected size: `5224067072` bytes (1,275,407 blocks of 4096).

### 4. Create the Dualboot GPT (OrangeFox + adb)
Boot the phone into the existing **OrangeFox recovery** (Volume Up + Power with USB connected), then from the host:
```bash
cd hakios-r8q-ios16
bash dualboot_r8q.sh backup       # dumps and verifies stock GPT, saves under ../backup/gpt-dualboot/
bash dualboot_r8q.sh plan 64      # builds new GPT images in memory/disk only, no device writes
# Review plan output: hakios 64 GiB at LBA 3116288..19893503, userdata ~162.37 GiB at 19893504..62458874
bash dualboot_r8q.sh write --yes  # writes backup GPT then primary GPT, verifies readback
```
After `write --yes`, reboot the phone back into **OrangeFox recovery** so the kernel rereads the new partition table (from the OrangeFox menu, or `adb reboot recovery`). Then verify:
```bash
bash dualboot_r8q.sh status       # shows new hakios/userdata sizes and /dev/block/by-name entries
bash dualboot_r8q.sh format-userdata   # formats the new Android userdata as f2fs (once)
```
`format-userdata` refuses to run if `userdata` is still smaller than 150 GiB, which catches an old/stale partition table.

### 5. Write iOS 16.5 to `hakios` (Fresh Install Only)
If HakiOS was already installed on the old `userdata`, its image is already at the same absolute LBA at the start of `hakios` — **skip this step**. For a fresh install, push the image to `/data` (not `/tmp`, which is a 3.4 GiB RAM disk) and write it to the new partition:
```bash
adb push userland/darwin16.img /data/darwin16.img
adb shell 'sha256sum /data/darwin16.img; dd if=/data/darwin16.img of=/dev/block/by-name/hakios bs=4M conv=fsync; rm -f /data/darwin16.img; sync'
```
Optional `jb.apfs`: write it in the last 128 MiB of `hakios` (`seek = hakios_total_4k_blocks - 32768`). The kernel reserves that tail separately from the persistent store.

### 6. Pack Payload & Boot Image
```bash
cd legacy-hackios
python3 xnuloader/mkpayload.py \
  -o r8q-ios16.payload \
  loader.efi=xnuloader/loader.efi \
  kernel=xnu-src/xnu-8796.121.2/BUILD/obj/DEVELOPMENT_ARM64_BCM2837/mach.development.bcm2837 \
  ramdisk=userland/root.flash.apfs \
  flashboot=userland/flashboot.apfs \
  --cmdline "bootcpu=7 ufs=2 ufs_native=1 ufs_write=1 root_apfs=ufs_hakios diskfs=1 touchscreen=1 buttons=1 battery=1 wifi=1 wifi_mac=02:11:22:33:44:55 gpu=1 cpufreq=1 cpus=7 adsp=1 sound=4 sound_below=48 sound_gain=0 haptic=5 rd=md0 debug=0x8 serial=3"
```
The entry must be named `loader.efi` (stage-0 `XnuLoader.c` looks for `"loader.efi"`), and `ramdisk` must be `root.flash.apfs` from the first `FLASHBOOT=1` build. Pack `BootShim.bin + SILICIUM_UEFI.fd + r8q-ios16.payload` (gzip) + `r8q.dtb` into a 64 MiB boot image with an AVB hash footer:
```bash
export MU=~/Projects/Mu-Silicium
export HK=~/Projects/legacy-hackios
python3 - <<'PY'
import gzip, os, subprocess, sys
mu, hk = os.environ['MU'], os.environ['HK']
shim = open(f'{mu}/BootShim/BootShim.bin', 'rb').read()
fd = open(f'{mu}/Build/r8qPkg/RELEASE_CLANGPDB/FV/SILICIUM_UEFI.fd', 'rb').read()
payload = open(f'{hk}/r8q-ios16.payload', 'rb').read()
dtb = open(f'{mu}/Resources/DTBs/r8q.dtb', 'rb').read()
blob = shim + fd + payload
blob += b'\0' * (-len(blob) % 16)
kernel = gzip.compress(blob, compresslevel=6, mtime=0) + dtb
open('/tmp/r8q-dualboot.kernel', 'wb').write(kernel)
out = f'{hk}/Mu-r8q-ios16.dualboot.img'
subprocess.check_call([sys.executable, f'{mu}/Resources/Scripts/mkbootimg.py',
    '--kernel', '/tmp/r8q-dualboot.kernel',
    '--ramdisk', f'{mu}/Resources/ramdisk',
    '--base', '0x10000000', '--kernel_offset', '0x00008000',
    '--ramdisk_offset', '0x01000000', '--tags_offset', '0x00000100',
    '--pagesize', '2048', '--header_version', '1', '-o', out])
subprocess.check_call(['avbtool', 'add_hash_footer', '--image', out,
    '--partition_size', '67108864', '--partition_name', 'boot', '--algorithm', 'NONE'])
PY
avbtool info_image --image Mu-r8q-ios16.dualboot.img | grep -E 'Image size|Original image size|Partition Name'
```
Expected boot image: exactly `67108864` bytes; `avbtool verify_image` succeeds with algorithm `NONE`.

### 7. Flash HakiOS and Test
From OrangeFox (device connected via adb):
```bash
bash dualboot_r8q.sh flash-hakios --reboot
```
The helper flashes `/dev/block/by-name/boot`, verifies SHA-256 readback, clears the recovery flag in `param`, and reboots. On first boot, verify touch, display, 7.0 GiB RAM window, and persistence (`/private/var` writes go to `hakios`). Serial log is available with the existing `serial=3 debug=0x8` cmdline and the `logdump` partition.

### 8. Switch Between Android and HakiOS
Both systems share the `boot` partition; only one is active at a time. **No data format is needed when switching after the initial setup.**

- **To Android**: boot OrangeFox recovery, then:
  ```bash
  bash dualboot_r8q.sh flash-android --reboot   # flashes backed-up stock_boot.img
  ```
- **Back to HakiOS**: boot OrangeFox recovery, then:
  ```bash
  bash dualboot_r8q.sh flash-hakios --reboot    # flashes Mu-r8q-ios16.dualboot.img
  ```
Keep OrangeFox installed; it is the recovery used for both systems. Do not flash TWRP.

### 9. 8 GB RAM (8/256 GB units)
`apply_r8q_ios16.py` moves the XNU payload to `0xA8000000` (reservation `0xA8000000–0xAC000000`) and raises `MAX_MEM_SIZE` to 8 GiB, giving a runtime window of `0xC0000000–0x280000000` = **7168 MiB (7.0 GiB)** instead of 6144 MiB. The matching Mu-Silicium UEFI patch reserves the same region (`XNU_PAYLOAD_BASE 0xA8000000` in `XnuLoader.h` and `MemoryMapLib.c`), and `BootShim.bin` is built with `-DPAYLOAD_BASE=0xA8000000`. The loader writes diagnostics to the GPT `logdump` partition.
