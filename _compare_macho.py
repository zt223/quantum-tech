"""对比四海原版 dylib 和我们的 dylib 的 Mach-O 结构"""
import zipfile, struct

SRC = r"D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa"
TARGET = "Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib"


def parse_macho_detail(d, label):
    print(f"=== {label} ({len(d)} bytes) ===")
    magic = struct.unpack(">I", d[:4])[0]
    if magic == 0xCAFEBABE:
        n = struct.unpack(">I", d[4:8])[0]
        print(f"  FAT binary, {n} slices")
        for i in range(n):
            ct, cs, off, sz, al = struct.unpack(">iiIII", d[8+i*20:8+i*20+20])
            print(f"    slice {i}: cputype=0x{ct:08X} cpusub=0x{cs & 0xFFFFFFFF:X} offset={off} size={sz}")
            parse_thin(d[off:off+sz], f"    [s{i}]")
    elif struct.unpack("<I", d[:4])[0] == 0xFEEDFACF:
        parse_thin(d, "")
    else:
        print(f"  未知 magic 0x{magic:08X}")


def parse_thin(s, indent):
    magic, ct, cs, ft, ncmds, szcmds, flags, rsvd = struct.unpack("<IiiIIIII", s[:32])
    ft_names = {1:"OBJECT", 2:"EXECUTE", 6:"DYLIB", 8:"BUNDLE", 9:"DYLIB_STUB"}
    print(f"{indent}thin: type={ft_names.get(ft, ft)} ncmds={ncmds} flags=0x{flags:08X}")
    off = 32
    for i in range(ncmds):
        cmd, cmdsize = struct.unpack("<II", s[off:off+8])
        names = {
            0x1:"SEGMENT", 0xC:"LOAD_DYLIB", 0xD:"ID_DYLIB", 0x19:"SEGMENT_64",
            0x1B:"UUID", 0x1D:"CODE_SIGNATURE", 0x24:"VERSION_MIN_IOS",
            0x2A:"SOURCE_VERSION", 0x2E:"BUILD_VERSION",
            0x80000022:"DYLD_INFO_ONLY", 0x80000028:"MAIN",
            0x8000001F:"LOAD_WEAK_DYLIB", 0x26:"FUNCTION_STARTS",
            0x29:"DYLIB_CODE_SIGN_DRS", 0x22:"DYLD_INFO",
            0x2B:"DYLIB_REEXPORT",
            0x80000025:"DYLD_EXPORTS_TRIE", 0x80000026:"DYLD_CHAINED_FIXUPS",
            0x8000001C:"REEXPORT_DYLIB", 0x80000018:"SEGMENT_64",
            0x80000029:"DYLIB_CODE_SIGN_DRS",
        }
        nm = names.get(cmd, f"0x{cmd:X}")
        extra = ""
        if cmd == 0x1D:
            do, ds = struct.unpack("<II", s[off+8:off+16])
            extra = f" offset=0x{do:X} size={ds}"
        elif cmd in (0xD, 0xC, 0x8000001F):
            no = struct.unpack("<I", s[off+8:off+12])[0]
            nm_str = s[off+no:off+cmdsize].split(b"\x00")[0].decode(errors="replace")
            extra = f' "{nm_str}"'
        elif cmd == 0x2E:
            minos, sdk, ntools = struct.unpack("<III", s[off+8:off+20])
            extra = f" minos={(minos>>16)&0xFF}.{(minos>>8)&0xFF}.{minos&0xFF} sdk={(sdk>>16)&0xFF}.{(sdk>>8)&0xFF}.{sdk&0xFF}"
        elif cmd == 0x1B:
            u = s[off+8:off+24]
            extra = f" uuid={u.hex()}"
        print(f"{indent}  {nm} size={cmdsize}{extra}")
        off += cmdsize


with zipfile.ZipFile(SRC) as z:
    orig = z.read(TARGET)
parse_macho_detail(orig, "四海原版 VCamLocalVideoV2")

print()
print("=" * 60)
print()

import os
for p in [
    r"D:\quantum-tech\ios-dylib\artifacts\VCamLocalVideoV2_13_stream_base.dylib",
    r"D:\quantum-tech\ios-dylib\artifacts\liblzkj_vcam.dylib",
]:
    if os.path.exists(p):
        d = open(p, "rb").read()
        parse_macho_detail(d, f"我们的: {os.path.basename(p)}")
        print()
