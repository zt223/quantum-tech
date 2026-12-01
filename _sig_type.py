import zipfile, struct

IPA = r"D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa"

FAT_MAGIC = 0xCAFEBABE
CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0


def slice_arm64(d):
    """从 fat 里取出 arm64 切片"""
    magic = struct.unpack(">I", d[:4])[0]
    if magic != FAT_MAGIC:
        return d if struct.unpack("<I", d[:4])[0] == 0xFEEDFACF else None
    nfat = struct.unpack(">I", d[4:8])[0]
    best = None
    for i in range(nfat):
        base = 8 + i * 20
        cputype, cpusub, off, size, align = struct.unpack(">iiIII", d[base:base+20])
        # arm64 = 0x0100000C ; arm64e = 0x0100000C|0x02
        if (cputype & 0x00FFFFFF) == 0x0000000C:
            if best is None:
                best = (off, size, cpusub)
    if best:
        return d[best[0]:best[0]+best[1]]
    return None


def analyze(d, label):
    s = slice_arm64(d)
    if not s:
        print(f"{label}: 无法取 arm64 切片")
        return
    ncmds = struct.unpack("<I", s[16:20])[0]
    off = 32
    sig = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack("<II", s[off:off+8])
        if cmd == 0x1D:
            dataoff, datasize = struct.unpack("<II", s[off+8:off+16])
            sig = (dataoff, datasize)
        off += cmdsize
    if not sig:
        print(f"{label}: arm64 切片未签名")
        return
    blob = s[sig[0]:sig[0]+sig[1]]
    magic = struct.unpack(">I", blob[:4])[0]
    count = struct.unpack(">I", blob[8:12])[0]
    types = []
    for i in range(count):
        b = 12 + i * 8
        btype, boff = struct.unpack(">II", blob[b:b+8])
        types.append(btype)
    has_cms = 0x10000 in types
    print(f"{label}: 已签名 blob={sig[1]} superblob={magic:08X} "
          f"slots={[hex(t) for t in types]}  CMS证书={'有(真证书)' if has_cms else '无(ad-hoc)'}")


with zipfile.ZipFile(IPA) as z:
    for n in ["Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib",
              "Payload/Aweme.app/Frameworks/DYYY229.dylib",
              "Payload/Aweme.app/Frameworks/libsubstrate.dylib"]:
        analyze(z.read(n), n.split("/")[-1])
