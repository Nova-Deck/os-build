#!/usr/bin/env python3
# patch-inputreader.py SRC OUT -- real axis ranges for real input devices in a Lepton 14 guest.
#
# Lepton's Android 14 EventHub (its frameworks/native patch "Hack EventHub until it works with our
# fake evdev events") fills every device's axis cache with the ranges of its own Wayland input
# pipes -- X/Y = waydroid.display_width/height, every other axis invalid -- because in Lepton's
# design /dev/input holds nothing else. The host gamepads novadeck-android links in are real evdev
# devices: their d-pad, triggers and right stick are dropped and the left stick reads off-scale.
#
# getAbsoluteAxisInfo() still asks the kernel (EVIOCGABS) for any device whose location is not
# "wayland", then returns the cached fake and discards the answer. This rewrites that one path so
# the kernel's answer is what goes out. Wayland pipes keep Lepton's code unchanged.
#
# It matches the CODE, not the file: the function is found by its exported symbol and the patch is
# applied only where the exact discard sequence is present. Exit 0: OUT written (patched, or SRC
# already was). 3: the sequence is not there -- a different Lepton build; nothing written. 1: SRC
# is not an aarch64 ELF with the symbol. Only the standard library: it runs on the device.
import os
import struct
import sys

SYMBOL = b"_ZNK7android8EventHub19getAbsoluteAxisInfoEiiPNS_19RawAbsoluteAxisInfoE"
NOP = 0xd503201f
MOV_X20_X3 = 0xaa0303f4       # outAxisInfo is kept in x20 for the whole function
# EVIOCGABS(axis) on the device's fd into the input_absinfo at sp+8; w21 = axis, x22 = device.
IOCTL_SETUP = [0x5288a009,    # mov  w9, #0x4500
               0x110102a8,    # add  w8, w21, #0x40
               0x72b00309,    # movk w9, #0x8018, lsl #16
               0xb94002c0,    # ldr  w0, [x22]
               0x2a090101,    # orr  w1, w8, w9
               0x910023e2]    # add  x2, sp, #0x8
MOV_W21_WZR = 0x2a1f03f5      # the success path: return OK, the ioctl's answer unused
MOV_X23_X0 = 0xaa0003f7       # after the error path's __errno call
ERR_TAIL = [0xb94002e8,       # ldr w8, [x23]
            0x4b0803f5]       # neg w21, w8   -> return -errno
# What goes in, after `cbnz w0, err`: input_absinfo {value, min, max, fuzz, flat, resolution} at
# sp+8 into RawAbsoluteAxisInfo {valid, min, max, flat, fuzz, resolution} at x20, valid when
# min != max -- AOSP's own rule. The error path keeps returning -errno, without the log line.
COPY_RESULT = [0x2941a7e8,    # ldp  w8, w9, [sp, #12]     min, max
               0x2942afea,    # ldp  w10, w11, [sp, #20]   fuzz, flat
               0xb9401fec,    # ldr  w12, [sp, #28]        resolution
               0x6b09011f,    # cmp  w8, w9
               0x1a9f07ed,    # cset w13, ne
               0x3900028d,    # strb w13, [x20]            valid
               0x2900a688,    # stp  w8, w9, [x20, #4]     min, max
               0x2901aa8b,    # stp  w11, w10, [x20, #12]  flat, fuzz
               0xb900168c]    # str  w12, [x20, #20]       resolution
ERR_LOAD = [0xb9400008,       # ldr w8, [x0]
            0x4b0803f5]       # neg w21, w8


class NoMatch(Exception):
    pass


def is_b(w): return w & 0xfc000000 == 0x14000000
def is_bl(w): return w & 0xfc000000 == 0x94000000
def is_cbz_w0(w): return w & 0xff00001f == 0x34000000
def is_cbnz_w0(w): return w & 0xff00001f == 0x35000000


def sext(v, bits):
    return v - (1 << bits) if v & (1 << (bits - 1)) else v


def b_target(pc, w): return pc + 4 * sext(w & 0x3ffffff, 26)
def cb_target(pc, w): return pc + 4 * sext((w >> 5) & 0x7ffff, 19)


def enc_b(pc, to, link=False):
    off = (to - pc) // 4
    if not -(1 << 25) <= off < (1 << 25):
        raise NoMatch(f"branch {pc:#x} -> {to:#x} out of range")
    return (0x94000000 if link else 0x14000000) | (off & 0x3ffffff)


def enc_cbnz_w0(pc, to):
    off = (to - pc) // 4
    if not -(1 << 18) <= off < (1 << 18):
        raise NoMatch(f"branch {pc:#x} -> {to:#x} out of range")
    return 0x35000000 | ((off & 0x7ffff) << 5)


def replacement(pc, success, unlock, errno_fn):
    """The words for [pc ...): cbnz to the error path, the copy, b success; then the error path."""
    err = pc + 4 * (1 + len(COPY_RESULT) + 1)
    return ([enc_cbnz_w0(pc, err)] + COPY_RESULT + [enc_b(pc + 4 * (1 + len(COPY_RESULT)), success)]
            + [enc_b(err, errno_fn, link=True)] + ERR_LOAD
            + [enc_b(err + 4 * (1 + len(ERR_LOAD)), unlock)])


def find_function(data):
    """(file offset, vaddr, size) of SYMBOL, from the section headers' symbol tables."""
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        raise ValueError("not a 64-bit little-endian ELF")
    (machine,) = struct.unpack_from("<H", data, 18)
    if machine != 183:
        raise ValueError(f"not aarch64 (e_machine {machine})")
    phoff, shoff = struct.unpack_from("<QQ", data, 32)
    phentsize, phnum, shentsize, shnum = struct.unpack_from("<HHHH", data, 54)
    sections = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * shentsize) for i in range(shnum)]
    for _, kind, _, _, off, size, link, _, _, entsize in sections:
        if kind not in (2, 11) or not entsize:          # SHT_SYMTAB, SHT_DYNSYM
            continue
        stroff = sections[link][4]
        for i in range(size // entsize):
            name, _, _, _, value, fsize = struct.unpack_from("<IBBHQQ", data, off + i * entsize)
            end = data.index(b"\0", stroff + name)
            if data[stroff + name:end] == SYMBOL and fsize:
                return vaddr_to_offset(data, phoff, phentsize, phnum, value), value, fsize
    raise ValueError(f"no symbol {SYMBOL.decode()}")


def vaddr_to_offset(data, phoff, phentsize, phnum, vaddr):
    for i in range(phnum):
        kind, _, off, va, _, filesz, _, _ = struct.unpack_from("<IIQQQQQQ", data, phoff + i * phentsize)
        if kind == 1 and va <= vaddr < va + filesz:     # PT_LOAD
            return off + vaddr - va
    raise ValueError(f"{vaddr:#x} is in no loaded segment")


def plan(words, vaddr):
    """(index, new words) for the discard path in the function's words, or NoMatch."""
    if MOV_X20_X3 not in words:
        raise NoMatch("outAxisInfo is not held in x20")
    n = len(IOCTL_SETUP)
    for i in range(len(words) - n - 1):                 # words[i + n + 1] is the branch
        if words[i:i + n] != IOCTL_SETUP or not is_bl(words[i + n]):
            continue
        k = i + n + 1                                   # the branch on the ioctl's result
        pc = vaddr + 4 * k
        if is_cbnz_w0(words[k]):                        # ours already?
            err = cb_target(pc, words[k])
            j = (err - vaddr) // 4
            if words[k + 1:k + 1 + len(COPY_RESULT)] == COPY_RESULT and words[j + 1:j + 3] == ERR_LOAD:
                return k, None
            raise NoMatch("the ioctl's result is branched on in an unknown way")
        if not is_cbz_w0(words[k]):
            raise NoMatch("the ioctl's result is branched on in an unknown way")
        success = cb_target(pc, words[k])
        s = (success - vaddr) // 4
        if not (0 <= s < len(words) - 1 and words[s] == MOV_W21_WZR and is_b(words[s + 1])):
            raise NoMatch("the success path does more than return OK -- the result may be used")
        unlock = b_target(success + 4, words[s + 1])
        for e in range(k + 1, min(k + 40, len(words) - 2)):   # the error path: __errno .. b unlock
            if words[e:e + 2] == ERR_TAIL and is_b(words[e + 2]) and \
                    b_target(vaddr + 4 * (e + 2), words[e + 2]) == unlock:
                break
        else:
            raise NoMatch("no error path returning -errno")
        calls = [c for c in range(k + 1, e) if is_bl(words[c]) and words[c + 1] == MOV_X23_X0]
        if not calls:
            raise NoMatch("no __errno call on the error path")
        errno_fn = b_target(vaddr + 4 * calls[0], words[calls[0]])
        new = replacement(pc, success, unlock, errno_fn)
        room = e + 3 - k
        if len(new) > room:
            raise NoMatch(f"the error path is {room} words, {len(new)} needed")
        return k, new + [NOP] * (room - len(new))
    raise NoMatch("no EVIOCGABS ioctl on the device's fd")


def main(argv):
    if len(argv) != 3:
        print(__doc__ or "usage: patch-inputreader.py SRC OUT", file=sys.stderr)
        return 2
    src, out = argv[1:]
    data = bytearray(open(src, "rb").read())
    try:
        off, vaddr, size = find_function(data)
        words = list(struct.unpack_from(f"<{size // 4}I", data, off))
    except (ValueError, struct.error, IndexError) as e:
        print(f"patch-inputreader: {src}: {e}", file=sys.stderr)
        return 1
    try:
        k, new = plan(words, vaddr)
    except NoMatch as e:
        print(f"patch-inputreader: {src}: not the expected EventHub code ({e}); not patched",
              file=sys.stderr)
        return 3
    if new is None:
        print(f"patch-inputreader: {src} is already patched")
    else:
        struct.pack_into(f"<{len(new)}I", data, off + 4 * k, *new)
        print(f"patch-inputreader: {len(new)} words at {vaddr + 4 * k:#x}: the kernel's axis "
              f"ranges now reach getAbsoluteAxisInfo's caller")
    # On disk before the caller records it as built: a handheld loses power mid-write, and a
    # truncated library recorded as good would be mounted into every later start.
    tmp = f"{out}.part"
    outdir = os.path.dirname(os.path.abspath(out))
    os.makedirs(outdir, exist_ok=True)
    with open(tmp, "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, 0o644)
    os.replace(tmp, out)
    dirfd = os.open(outdir, os.O_RDONLY)
    try:
        os.fsync(dirfd)
    finally:
        os.close(dirfd)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
