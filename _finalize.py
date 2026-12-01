import struct, zipfile, os

DYLIB = r"D:\quantum-tech\ios-dylib\artifacts\liblzkj_vcam.dylib"
SRC_IPA = r"D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa"
OUT_IPA = r"D:\quantum-tech\output\量子科技_抖音_LZKJ自研v2.ipa"
TARGET = "Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib"


def slices(d):
    magic = struct.unpack(">I", d[:4])[0]
    if magic != 0xCAFEBABE:
        return [("thin", d)]
    n = struct.unpack(">I", d[4:8])[0]
    out = []
    for i in range(n):
        cputype, cpusub, off, size, align = struct.unpack(">iiIII", d[8+i*20: 8+i*20+20])
        name = {0x0100000C: "arm64", 0x0100000C | 0x02000000: "arm64e", 0x02000000 | 0x0C: "arm64e"}.get(cputype, hex(cputype))
        if cpusub == 2 and name == "arm64":
            name = "arm64e"
        out.append((name, d[off:off+size]))
    return out


d = open(DYLIB, "rb").read()
print(f"文件: {len(d)/1024:.1f} KB  magic=0x{struct.unpack('>I', d[:4])[0]:08X}")

for name, s in slices(d):
    ncmds = struct.unpack("<I", s[16:20])[0]
    off, sig = 32, None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack("<II", s[off:off+8])
        if cmd == 0x1D:
            sig = struct.unpack("<II", s[off+8:off+16])
        off += cmdsize
    if sig:
        blob = s[sig[0]:sig[0]+sig[1]]
        cnt = struct.unpack(">I", blob[8:12])[0]
        types = [struct.unpack(">I", blob[12+i*8:16+i*8])[0] for i in range(cnt)]
        cms = "真证书" if 0x10000 in types else "ad-hoc"
        print(f"  {name:8s} 已签名 blob={sig[1]:>7} 类型={cms} slots={[hex(t) for t in types]}")
    else:
        print(f"  {name:8s} 未签名")

print("\n注入...")
dylib = d
replaced = False
os.makedirs(os.path.dirname(OUT_IPA), exist_ok=True)
with zipfile.ZipFile(SRC_IPA) as zin, zipfile.ZipFile(OUT_IPA, "w", zipfile.ZIP_DEFLATED) as zout:
    for item in zin.infolist():
        data = zin.read(item.filename)
        if item.filename == TARGET:
            zout.writestr(item, dylib)
            replaced = True
        else:
            zout.writestr(item, data)
print(f"  替换成功: {replaced}")
print(f"  输出: {OUT_IPA}  ({os.path.getsize(OUT_IPA)/1024/1024:.1f} MB)")
