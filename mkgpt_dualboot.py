#!/usr/bin/env python3
"""Build a dualboot GPT for Samsung Galaxy S20 FE 4G (r8q, 256 GB, 4096-byte sectors).

Takes the stock primary GPT (the first 64 KiB of /dev/block/sda), shrinks the existing
`userdata` partition from the front to make a dedicated `hakios` partition, and writes:

  <prefix>.primary.bin   LBA 0 .. 5      (6 sectors, dd seek=0)
  <prefix>.backup.bin    last 5 sectors  (entries + backup header, dd seek=<total-5>)

The `hakios` partition starts at the old `userdata` start LBA, so an HakiOS image already
written at the beginning of userdata stays in place; `userdata` moves to the tail and must
be formatted once for Android.

Usage:
  mkgpt_dualboot.py --gpt sda_gpt.bin --hakios-gib 64 --out-prefix gpt-dualboot
"""
import argparse
import os
import struct
import sys
import uuid
import zlib

SECTOR = 4096
GPT_ENTRY_AREA_SECTORS = 4          # Samsung stores 128-entry-sized area (16 KiB) even with 40 entries
PRIMARY_SECTORS = 1 + 1 + GPT_ENTRY_AREA_SECTORS   # MBR + header + entries = 6 sectors
BACKUP_SECTORS = GPT_ENTRY_AREA_SECTORS + 1        # entries + header = 5 sectors
APFS_TYPE = uuid.UUID("7c3457ef-0000-11aa-aa11-00306543ecac")
HAKIOS_NAME = "hakios"
USERDATA_NAME = "userdata"


def guid_to_bytes(guid):
    return guid.bytes_le


def bytes_to_guid(raw):
    return uuid.UUID(bytes_le=raw)


def parse_primary(dump):
    if len(dump) < PRIMARY_SECTORS * SECTOR:
        raise ValueError("GPT dump too short: need at least 24576 bytes")
    mbr = dump[:SECTOR]
    if mbr[510:512] != b"\x55\xaa":
        raise ValueError("missing protective MBR signature")
    header = dump[SECTOR:SECTOR + 92]
    fields = struct.unpack_from("<8sIIIIQQQQ16sQIII", header, 0)
    sig, rev, hsz, crc, res, cur, bak, first, last, diskguid, entlba, nent, entsz, entcrc = fields
    if sig != b"EFI PART" or hsz != 92:
        raise ValueError("not a GPT primary header")
    hh = bytearray(header)
    hh[16:20] = b"\0" * 4
    if zlib.crc32(bytes(hh)) & 0xFFFFFFFF != crc:
        raise ValueError("primary header CRC mismatch")
    if entlba != 2 or entsz != 128 or nent <= 0:
        raise ValueError("unexpected GPT entries layout")
    entries_raw = dump[SECTOR * 2:SECTOR * 2 + nent * entsz]
    if zlib.crc32(entries_raw) & 0xFFFFFFFF != entcrc:
        raise ValueError("primary entries CRC mismatch")
    if bak != last + 5:
        raise ValueError(f"unexpected GPT geometry: last usable {last}, backup header {bak}")
    entries = []
    for i in range(nent):
        e = entries_raw[i * entsz:(i + 1) * entsz]
        if e[:16] == b"\0" * 16:
            entries.append(None)
            continue
        tguid, uguid = bytes_to_guid(e[:16]), bytes_to_guid(e[16:32])
        start, end, attr = struct.unpack_from("<QQQ", e, 32)
        name = e[56:128].decode("utf-16le").rstrip("\0")
        entries.append({
            "index": i, "type": tguid, "uniq": uguid, "start": start, "end": end,
            "attr": attr, "name": name,
        })
    return {
        "mbr": mbr, "header": header, "nent": nent, "entsz": entsz,
        "diskguid": bytes_to_guid(diskguid), "cur": cur, "bak": bak,
        "first": first, "last": last, "entries": entries,
    }


def pack_entry(entry):
    e = bytearray(128)
    e[0:16] = guid_to_bytes(entry["type"])
    e[16:32] = guid_to_bytes(entry["uniq"])
    struct.pack_into("<QQQ", e, 32, entry["start"], entry["end"], entry["attr"])
    name = entry["name"].encode("utf-16le")
    if len(name) > 72:
        raise ValueError("partition name too long")
    e[56:56 + len(name)] = name
    return bytes(e)


def make_header(template, current_lba, backup_lba, first_usable, last_usable,
                diskguid, entry_lba, nent, entsz, entries_crc):
    h = bytearray(template)
    h[0:8] = b"EFI PART"
    struct.pack_into("<I", h, 8, 0x00010000)
    struct.pack_into("<I", h, 12, 92)
    struct.pack_into("<I", h, 16, 0)
    struct.pack_into("<I", h, 20, 0)
    struct.pack_into("<Q", h, 24, current_lba)
    struct.pack_into("<Q", h, 32, backup_lba)
    struct.pack_into("<Q", h, 40, first_usable)
    struct.pack_into("<Q", h, 48, last_usable)
    h[56:72] = guid_to_bytes(diskguid)
    struct.pack_into("<Q", h, 72, entry_lba)
    struct.pack_into("<I", h, 80, nent)
    struct.pack_into("<I", h, 84, entsz)
    struct.pack_into("<I", h, 88, entries_crc)
    crc = zlib.crc32(bytes(h)) & 0xFFFFFFFF
    struct.pack_into("<I", h, 16, crc)
    return bytes(h)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--gpt", required=True, help="stock primary GPT dump (>= 24576 bytes)")
    ap.add_argument("--hakios-gib", type=int, default=64, help="size of the new hakios partition in GiB")
    ap.add_argument("--out-prefix", required=True, help="output prefix for .primary.bin and .backup.bin")
    ap.add_argument("--min-userdata-gib", type=int, default=32,
                    help="refuse if the remaining Android userdata would be smaller than this")
    args = ap.parse_args()

    if args.hakios_gib < 16:
        sys.exit("refusing: HakiOS needs more than 12 GiB (image + persistent data), use >= 16 GiB")
    dump = open(args.gpt, "rb").read()
    gpt = parse_primary(dump)
    total = gpt["bak"] + 1
    if total != gpt["bak"] + 1 or total * SECTOR < 0:
        sys.exit("bad total sector count")
    # total size in bytes must fit the protective MBR entry (in 4096-byte logical sectors)
    mbr_part = gpt["mbr"][446:462]
    mbr_start, mbr_size = struct.unpack_from("<II", mbr_part, 8)
    if mbr_start != 1 or mbr_start + mbr_size != total:
        sys.exit(f"protective MBR does not cover the device (start={mbr_start}, size={mbr_size}, total={total})")

    entries = [dict(e) if e else None for e in gpt["entries"]]
    userdata = next((e for e in entries if e and e["name"] == USERDATA_NAME), None)
    if userdata is None:
        sys.exit("no userdata partition in GPT")
    if any(e and e["name"] == HAKIOS_NAME for e in entries):
        sys.exit("a partition named hakios already exists")
    if userdata["end"] != gpt["last"]:
        sys.exit("userdata is not the last partition; refusing to guess layout")
    hakios_blocks = args.hakios_gib * (1024 ** 3) // SECTOR
    old_start, old_end = userdata["start"], userdata["end"]
    total_user_blocks = old_end - old_start + 1
    new_user_blocks = total_user_blocks - hakios_blocks
    if new_user_blocks < args.min_userdata_gib * (1024 ** 3) // SECTOR:
        sys.exit(f"refusing: Android userdata would only have {new_user_blocks * SECTOR / 2**30:.2f} GiB")

    new_hakios = {
        "type": APFS_TYPE,
        "uniq": uuid.uuid4(),
        "start": old_start,
        "end": old_start + hakios_blocks - 1,
        "attr": 0,
        "name": HAKIOS_NAME,
    }
    new_userdata = {
        "type": userdata["type"],
        "uniq": userdata["uniq"],
        "start": old_start + hakios_blocks,
        "end": old_end,
        "attr": userdata["attr"],
        "name": USERDATA_NAME,
    }
    # keep the old userdata entry index for userdata and append hakios, or vice versa:
    # put hakios in userdata's old slot and append userdata as a new entry. Either is valid;
    # names are what Android and HakiOS use, and the entry count stays unchanged.
    entries[userdata["index"]] = new_hakios
    empty = next((i for i, e in enumerate(entries) if e is None), None)
    if empty is None:
        sys.exit("no free GPT entry slot")
    entries[empty] = new_userdata

    nent, entsz = gpt["nent"], gpt["entsz"]
    entries_raw = b"".join(pack_entry(e) if e else b"\0" * 128 for e in entries)
    entries_raw += b"\0" * (nent * entsz - len(entries_raw))
    entries_crc = zlib.crc32(entries_raw) & 0xFFFFFFFF
    entries_area = entries_raw + b"\0" * (GPT_ENTRY_AREA_SECTORS * SECTOR - len(entries_raw))

    # primary: MBR LBA0, header LBA1, entries LBA2..5; backup: entries at total-5..total-2, header total-1
    prim_header = make_header(gpt["header"], 1, total - 1, gpt["first"], gpt["last"],
                              gpt["diskguid"], 2, nent, entsz, entries_crc)
    back_header = make_header(gpt["header"], total - 1, 1, gpt["first"], gpt["last"],
                              gpt["diskguid"], total - 5, nent, entsz, entries_crc)
    header_sector = b"\0" * (SECTOR - 92)
    primary = gpt["mbr"] + prim_header + header_sector + entries_area
    backup = entries_area + back_header + header_sector
    assert len(primary) == PRIMARY_SECTORS * SECTOR, len(primary)
    assert len(backup) == BACKUP_SECTORS * SECTOR, len(backup)

    p_path = args.out_prefix + ".primary.bin"
    b_path = args.out_prefix + ".backup.bin"
    open(p_path, "wb").write(primary)
    open(b_path, "wb").write(backup)

    print(f"device: total {total} sectors of {SECTOR} bytes = {total * SECTOR / 2**30:.2f} GiB")
    print(f"hakios: LBA {new_hakios['start']}..{new_hakios['end']} "
          f"({hakios_blocks} sectors, {args.hakios_gib} GiB)")
    print(f"userdata: LBA {new_userdata['start']}..{new_userdata['end']} "
          f"({new_user_blocks} sectors, {new_user_blocks * SECTOR / 2**30:.2f} GiB)")
    print(f"write primary: {p_path} ({len(primary)} bytes) -> dd bs=4096 seek=0")
    print(f"write backup:  {b_path} ({len(backup)} bytes) -> dd bs=4096 seek={total - 5}")
    print("entries crc: %08x  primary header crc: %08x  backup header crc: %08x" % (
        entries_crc,
        struct.unpack_from("<I", prim_header, 16)[0],
        struct.unpack_from("<I", back_header, 16)[0]))


if __name__ == "__main__":
    main()
