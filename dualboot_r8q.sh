#!/usr/bin/env bash
# r8q (SM-G781B, 256 GB) Android + HakiOS dualboot helper, run from the host while the
# phone is booted into OrangeFox recovery (adb available).
#
#   dualboot_r8q.sh backup                 dump and verify the current GPT (primary + backup)
#   dualboot_r8q.sh plan [GIB]             build new GPT images (default 64 GiB hakios), no device writes
#   dualboot_r8q.sh write --yes            write the generated GPT to /dev/block/sda, verify readback
#   dualboot_r8q.sh status                 show current GPT and /dev/block/by-name entries on device
#   dualboot_r8q.sh format-userdata        format the new Android userdata partition as f2fs
#   dualboot_r8q.sh flash-hakios [--reboot]
#   dualboot_r8q.sh flash-android [--reboot]
#
# Layout produced by plan:
#   hakios   = old userdata start .. +GIB     (APFS type, keeps existing HakiOS data in place)
#   userdata = rest of old userdata           (same type/unique GUID, new start LBA, format once for Android)
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PROJECT=/home/fikry/Projects
BACKUP=${BACKUP:-$PROJECT/backup}
BASE="$BACKUP/gpt-dualboot"
LATEST="$BASE/latest"
HAKIOS_IMG=${HAKIOS_IMG:-$BACKUP/Mu-r8q-ios16.dualboot.img}
ANDROID_IMG=${ANDROID_IMG:-$BACKUP/stock_boot.img}
SECTOR=4096

die() { echo "ERROR: $*" >&2; exit 1; }

need_recovery() {
    local state uid
    state=$(adb get-state 2>/dev/null || true)
    [ "$state" = "recovery" ] || [ "$state" = "device" ] || die "adb device not found (boot OrangeFox recovery and connect USB)"
    uid=$(adb shell 'id -u' 2>/dev/null | tr -d '\r' || true)
    [ "$uid" = "0" ] || die "adb shell is not root; boot OrangeFox recovery (existing recovery, do NOT flash TWRP)"
    adb shell 'test -b /dev/block/sda' >/dev/null 2>&1 || die "/dev/block/sda not found on device"
}

device_total_sectors() {
    local bytes
    bytes=$(adb shell 'blockdev --getsize64 /dev/block/sda 2>/dev/null || true' | tr -d '\r')
    if [[ "$bytes" =~ ^[0-9]+$ ]] && [ "$bytes" -gt 0 ]; then
        echo $((bytes / SECTOR))
        return
    fi
    bytes=$(adb shell 'cat /sys/block/sda/size' | tr -d '\r')
    [[ "$bytes" =~ ^[0-9]+$ ]] || die "cannot determine /dev/block/sda size"
    echo $((bytes * 512 / SECTOR))
}

dump_gpt_to() {
    local dir=$1 total=$2
    adb exec-out "dd if=/dev/block/sda bs=4096 count=16 2>/dev/null" > "$dir/stock-primary-64k.bin"
    adb exec-out "dd if=/dev/block/sda bs=4096 skip=$((total - 5)) count=5 2>/dev/null" > "$dir/stock-backup-5s.bin"
    adb shell 'cat /proc/partitions; echo ---; ls -l /dev/block/by-name 2>/dev/null || true' > "$dir/device.txt" 2>&1 || true
    echo "$total" > "$dir/total_sectors.txt"
}

verify_stock_gpt() {
    local dir=$1
    python3 - "$dir" <<'PY'
import struct, sys, zlib, uuid, os
d = sys.argv[1]
SECTOR = 4096
total = int(open(os.path.join(d, 'total_sectors.txt')).read().strip())
prim = open(os.path.join(d, 'stock-primary-64k.bin'), 'rb').read()
back = open(os.path.join(d, 'stock-backup-5s.bin'), 'rb').read()
assert len(prim) >= 24576, len(prim)
assert len(back) == 5 * SECTOR, len(back)
h = prim[SECTOR:SECTOR+92]
sig,rev,hsz,crc,res,cur,bak,first,last,diskguid,entlba,nent,entsz,entcrc = struct.unpack_from('<8sIIIIQQQQ16sQIII', h, 0)
hh = bytearray(h); hh[16:20] = b'\0'*4
assert sig == b'EFI PART' and hsz == 92, (sig, hsz)
assert zlib.crc32(bytes(hh)) & 0xffffffff == crc, 'primary header crc'
assert cur == 1 and bak == total - 1, (cur, bak, total)
assert first == 6 and last == total - 6, (first, last)
assert entlba == 2 and entsz == 128 and nent == 40, (entlba, entsz, nent)
ent_p = prim[2*SECTOR:2*SECTOR+nent*entsz]
assert zlib.crc32(ent_p) & 0xffffffff == entcrc, 'primary entries crc'
bh = back[-SECTOR:-SECTOR+92]
bsig,brev,bhsz,bcrc,bres,bcur,bbak,bfirst,blast,bguid,bentlba,bnent,bentsz,bentcrc = struct.unpack_from('<8sIIIIQQQQ16sQIII', bh, 0)
bhh = bytearray(bh); bhh[16:20] = b'\0'*4
assert bsig == b'EFI PART' and bhsz == 92, 'backup header'
assert zlib.crc32(bytes(bhh)) & 0xffffffff == bcrc, 'backup header crc'
assert bcur == total - 1 and bbak == 1, (bcur, bbak)
assert bentlba == total - 5, (bentlba, total - 5)
assert bentsz == entsz and bnent == nent and bentcrc == entcrc, 'backup entries identity'
ent_b = back[:nent*entsz]
assert ent_b == ent_p, 'backup entries differ from primary entries'
assert bguid == diskguid, 'disk GUID differs'
names = []
for i in range(nent):
    e = ent_p[i*128:(i+1)*128]
    if e[:16] == b'\0'*16:
        continue
    f,l,attr = struct.unpack_from('<QQQ', e, 32)
    name = e[56:128].decode('utf-16le').rstrip('\0')
    names.append(f'{i:2d} {name:16s} LBA {f}..{l} ({((l-f+1)*SECTOR)/2**30:.2f} GiB)')
print('\n'.join(names[-4:]))
print('stock GPT verified: total', total, 'sectors,', total*SECTOR/2**30, 'GiB; disk GUID', uuid.UUID(bytes_le=diskguid))
PY
}

cmd_backup() {
    need_recovery
    mkdir -p "$BASE"
    local ts dir total
    ts=$(date +%Y%m%d-%H%M%S)
    dir="$BASE/stock-$ts"
    mkdir -p "$dir"
    total=$(device_total_sectors)
    dump_gpt_to "$dir" "$total"
    verify_stock_gpt "$dir"
    ln -sfn "$dir" "$LATEST"
    echo "saved stock GPT + device info to $dir"
    echo "latest -> $dir"
}

cmd_plan() {
    local gib=${1:-64}
    [ -d "$LATEST" ] || die "run 'backup' first"
    local dir="$LATEST"
    python3 "$HERE/mkgpt_dualboot.py" --gpt "$dir/stock-primary-64k.bin" \
        --hakios-gib "$gib" --out-prefix "$dir/dualboot" | tee "$dir/plan.txt"
    # verify generated primary/backup images before any write
    python3 - "$dir" <<'PY'
import struct, sys, zlib, os, uuid
d = sys.argv[1]
SECTOR = 4096
total = int(open(os.path.join(d, 'total_sectors.txt')).read().strip())
prim = open(os.path.join(d, 'dualboot.primary.bin'), 'rb').read()
back = open(os.path.join(d, 'dualboot.backup.bin'), 'rb').read()
assert len(prim) == 6 * SECTOR and len(back) == 5 * SECTOR
def hdr(h, cur, bak, entlba):
    sig,rev,hsz,crc,res,c,ba,first,last,diskguid,elba,nent,entsz,entcrc = struct.unpack_from('<8sIIIIQQQQ16sQIII', h, 0)
    hh = bytearray(h[:hsz]); hh[16:20] = b'\0'*4
    assert sig == b'EFI PART' and hsz == 92 and zlib.crc32(bytes(hh)) & 0xffffffff == crc
    assert c == cur and ba == bak and elba == entlba, (c, ba, elba)
    return nent, entsz, entcrc, diskguid
nent, entsz, entcrc, dguid = hdr(prim[SECTOR:SECTOR+92], 1, total-1, 2)
bnent, bentsz, bentcrc, bdguid = hdr(back[-SECTOR:-SECTOR+92], total-1, 1, total-5)
assert (nent, entsz, entcrc, dguid) == (bnent, bentsz, bentcrc, bdguid)
ent = prim[2*SECTOR:2*SECTOR+nent*entsz]
assert back[:nent*entsz] == ent and zlib.crc32(ent) & 0xffffffff == entcrc
found = {}
for i in range(nent):
    e = ent[i*128:(i+1)*128]
    if e[:16] == b'\0'*16: continue
    t = uuid.UUID(bytes_le=e[:16]); u = uuid.UUID(bytes_le=e[16:32]); f,l,a = struct.unpack_from('<QQQ', e, 32)
    name = e[56:128].decode('utf-16le').rstrip('\0')
    found[name] = (t,u,f,l)
assert 'hakios' in found and 'userdata' in found
hk, ud = found['hakios'], found['userdata']
assert hk[3] - hk[2] + 1 > 2042368 + 32768
assert ud[2] == hk[3] + 1
print('new GPT verified:')
print('  hakios  ', hk[2], '..', hk[3], f'({(hk[3]-hk[2]+1)*4/1024/1024:.2f} GiB)', hk[0])
print('  userdata', ud[2], '..', ud[3], f'({(ud[3]-ud[2]+1)*4/1024/1024:.2f} GiB)', ud[0])
PY
}

cmd_write() {
    [ "${1:-}" = "--yes" ] || die "refusing to write GPT without --yes (this rewrites the partition table)"
    need_recovery
    [ -f "$LATEST/dualboot.primary.bin" ] && [ -f "$LATEST/dualboot.backup.bin" ] || die "run 'plan' first"
    local dir="$LATEST" total psha bsha
    total=$(cat "$dir/total_sectors.txt")
    adb shell 'umount /data /cache /system /vendor /product /odm 2>/dev/null || true; umount -l /data /cache 2>/dev/null || true' >/dev/null 2>&1 || true
    adb push "$dir/dualboot.primary.bin" /tmp/gpt-dualboot.primary.bin >/dev/null
    adb push "$dir/dualboot.backup.bin" /tmp/gpt-dualboot.backup.bin >/dev/null
    echo "writing backup GPT at LBA $((total - 5)) ..."
    adb shell "dd if=/tmp/gpt-dualboot.backup.bin of=/dev/block/sda bs=4096 seek=$((total - 5)) conv=fsync"
    echo "writing primary GPT at LBA 0 ..."
    adb shell "dd if=/tmp/gpt-dualboot.primary.bin of=/dev/block/sda bs=4096 seek=0 conv=fsync"
    adb shell 'sync'
    adb shell 'rm -f /tmp/gpt-dualboot.primary.bin /tmp/gpt-dualboot.backup.bin' >/dev/null || true
    adb exec-out "dd if=/dev/block/sda bs=4096 count=6 2>/dev/null" > /tmp/opencode/readback.primary.bin
    adb exec-out "dd if=/dev/block/sda bs=4096 skip=$((total - 5)) count=5 2>/dev/null" > /tmp/opencode/readback.backup.bin
    cmp "$dir/dualboot.primary.bin" /tmp/opencode/readback.primary.bin || die "primary GPT readback mismatch!"
    cmp "$dir/dualboot.backup.bin" /tmp/opencode/readback.backup.bin || die "backup GPT readback mismatch!"
    echo "GPT readback matches written images."
    if adb shell 'blockdev --rereadpt /dev/block/sda' >/dev/null 2>&1; then
        echo "kernel partition table re-read requested."
    else
        echo "NOTE: blockdev --rereadpt failed; reboot to recovery (OrangeFox menu) so the new GPT is parsed."
    fi
    adb shell 'ls -l /dev/block/by-name/hakios /dev/block/by-name/userdata 2>/dev/null; cat /proc/partitions' || true
    echo "Next: reboot to recovery if hakios/userdata sizes are not yet the new ones, then format userdata and flash boot."
}

cmd_status() {
    need_recovery
    local total dir
    total=$(device_total_sectors)
    dir=$(mktemp -d /tmp/opencode/gpt-status.XXXXXX)
    dump_gpt_to "$dir" "$total"
    python3 - "$dir" <<'PY'
import struct, sys, os
d = sys.argv[1]; SECTOR = 4096
prim = open(os.path.join(d, 'stock-primary-64k.bin'), 'rb').read()
nent, entsz = struct.unpack_from('<II', prim, SECTOR + 80)
ent = prim[2*SECTOR:2*SECTOR+nent*entsz]
for i in range(nent):
    e = ent[i*128:(i+1)*128]
    if e[:16] == b'\0'*16: continue
    f,l,a = struct.unpack_from('<QQQ', e, 32)
    name = e[56:128].decode('utf-16le').rstrip('\0')
    if name in ('userdata','hakios','logdump','boot','recovery','metadata','super'):
        print(f'{i:2d} {name:16s} LBA {f}..{l} ({((l-f+1)*SECTOR)/2**30:.2f} GiB)')
PY
    echo "--- device by-name ---"
    adb shell 'ls -l /dev/block/by-name/hakios /dev/block/by-name/userdata /dev/block/by-name/boot 2>&1; for d in hakios userdata boot; do p=/dev/block/by-name/$d; [ -e "$p" ] && echo "$d: $(blockdev --getsize64 "$p" 2>/dev/null) bytes"; done' || true
    rm -rf "$dir"
}

cmd_flash() {
    local which=$1 img=$2 reboot=${3:-}
    [ -f "$img" ] || die "missing image $img"
    need_recovery
    local sum dsum
    sum=$(sha256sum "$img" | awk '{print $1}')
    echo "flashing $img ($(stat -c %s "$img") bytes, sha256 $sum) -> /dev/block/by-name/boot"
    adb push "$img" /tmp/dualboot-boot.img >/dev/null
    dsum=$(adb shell 'sha256sum /tmp/dualboot-boot.img' | awk '{print $1}' | tr -d '\r')
    [ "$dsum" = "$sum" ] || die "pushed boot image sha256 mismatch: $dsum != $sum"
    adb shell "dd if=/tmp/dualboot-boot.img of=/dev/block/by-name/boot bs=65536 conv=fsync && sync" >/dev/null
    adb shell 'rm -f /tmp/dualboot-boot.img' >/dev/null || true
    local rsum
    rsum=$(adb exec-out "dd if=/dev/block/by-name/boot bs=65536 2>/dev/null" | sha256sum | awk '{print $1}')
    [ "$rsum" = "$sum" ] || die "boot readback sha256 mismatch: $rsum != $sum"
    echo "boot readback verified."
    adb shell "dd if=/dev/zero of=/dev/block/by-name/param bs=1 count=1 conv=notrunc; sync" >/dev/null
    if [ "$reboot" = "--reboot" ]; then
        echo "rebooting ..."
        adb reboot
    fi
}

cmd_format_userdata() {
    need_recovery
    local size
    size=$(adb shell 'blockdev --getsize64 /dev/block/by-name/userdata' | tr -d '\r')
    echo "userdata size: $size bytes"
    [ "$size" -gt $((150 * 1024 * 1024 * 1024)) ] || die "userdata looks too small/old GPT not reread; reboot recovery first"
    if adb shell 'test -x /system/bin/twrp'; then
        # OrangeFox maps userdata through dm-5 while mounted; its own formatter unmaps it first.
        adb shell 'set -e; /system/bin/twrp unmount /data >/dev/null 2>&1 || true; /system/bin/twrp format data'
        echo "userdata formatted as f2fs (OrangeFox format data; metadata also reset)."
        return
    fi
    # Fallback for a non-OrangeFox recovery that exposes make_f2fs/mkfs.f2fs directly.
    adb shell 'set -e; MK=""; for b in mkfs.f2fs make_f2fs; do MK=$(command -v "$b" 2>/dev/null || true); [ -n "$MK" ] && break; done; [ -n "$MK" ] || MK=/sbin/mkfs.f2fs; [ -x "$MK" ] || MK=/sbin/make_f2fs; [ -x "$MK" ] || { echo "mkfs.f2fs/make_f2fs not found" >&2; exit 1; }; echo "using $MK"; "$MK" -f /dev/block/by-name/userdata; sync'
    echo "userdata formatted as f2fs."
}

case "${1:-}" in
    backup) shift; cmd_backup "$@" ;;
    plan) shift; cmd_plan "$@" ;;
    write) shift; cmd_write "$@" ;;
    status) shift; cmd_status "$@" ;;
    flash-hakios) shift; cmd_flash hakios "$HAKIOS_IMG" "${1:-}" ;;
    flash-android) shift; cmd_flash android "$ANDROID_IMG" "${1:-}" ;;
    format-userdata) shift; cmd_format_userdata "$@" ;;
    *) sed -n '2,25p' "$0" >&2; exit 2 ;;
esac
