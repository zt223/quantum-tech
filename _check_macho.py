"""校验自研 dylib 的 Mach-O 头与依赖"""
import struct, sys

path = sys.argv[1]
d = open(path, "rb").read()

magic = struct.unpack("<I", d[:4])[0]
assert magic == 0xFEEDFACF, hex(magic)
cputype, cpusub, filetype, ncmds, sizeofcmds, flags, _ = struct.unpack("<iiIIIII", d[4:32])

FT = {6: "MH_DYLIB", 2: "MH_EXECUTE", 8: "MH_BUNDLE"}
print(f"filetype : {FT.get(filetype, filetype)}")
print(f"cputype  : 0x{cputype:X} (arm64)")
print(f"ncmds    : {ncmds}")

off = 32
deps, idname = [], None
for _ in range(ncmds):
    cmd, cmdsize = struct.unpack("<II", d[off:off+8])
    if cmd in (0xC, 0x8000001F):          # LC_LOAD_DYLIB / LC_LOAD_WEAK_DYLIB
        nameoff = struct.unpack("<I", d[off+8:off+12])[0]
        s = d[off+nameoff:off+cmdsize].split(b"\0")[0].decode("utf-8", "replace")
        deps.append(s)
    elif cmd == 0xD:                       # LC_ID_DYLIB
        nameoff = struct.unpack("<I", d[off+8:off+12])[0]
        idname = d[off+nameoff:off+cmdsize].split(b"\0")[0].decode("utf-8", "replace")
    off += cmdsize

print(f"install  : {idname}")
print("depends  :")
for x in deps:
    print(f"   {x}")

bad = [x for x in deps if "substrate" in x.lower()]
print("\nsubstrate 依赖:", "有(不通过)" if bad else "无 ✅")
