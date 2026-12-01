import zipfile, struct

IPA = r"D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa"
OURS = r"D:\quantum-tech\ios-dylib\artifacts\liblzkj_vcam.dylib"


def sig_info(d, label):
    magic = struct.unpack("<I", d[:4])[0]
    if magic != 0xFEEDFACF:
        print(f"{label}: 非 arm64 Mach-O (magic 0x{magic:X})")
        return
    ncmds = struct.unpack("<I", d[16:20])[0]
    off = 32
    sig = None
    uuid = False
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack("<II", d[off:off+8])
        if cmd == 0x1D:  # LC_CODE_SIGNATURE
            dataoff, datasize = struct.unpack("<II", d[off+8:off+16])
            sig = (dataoff, datasize)
        elif cmd == 0x1B:
            uuid = True
        off += cmdsize
    if sig:
        print(f"{label}: 已签名  blob={sig[1]} bytes @0x{sig[0]:X}  UUID={uuid}")
    else:
        print(f"{label}: 未签名  UUID={uuid}")


print("=== 我们的 dylib ===")
sig_info(open(OURS, "rb").read(), "liblzkj_vcam.dylib")

print("\n=== 四海原包里的 dylib / framework 主文件 ===")
targets = [
    "Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib",
    "Payload/Aweme.app/Frameworks/DYYY229.dylib",
    "Payload/Aweme.app/Frameworks/LoadControl.dylib",
    "Payload/Aweme.app/Frameworks/libsubstrate.dylib",
    "Payload/Aweme.app/Frameworks/AwemeCore.framework/AwemeCore",
]
with zipfile.ZipFile(IPA) as z:
    names = set(z.namelist())
    for t in targets:
        if t in names:
            sig_info(z.read(t), t.split("/")[-1])
        else:
            print(f"{t}: 不存在")

    # PlugIns 主二进制签名状态
    for n in sorted(names):
        if n.endswith(".appex/") or "/_CodeSignature/" in n:
            continue
        if ".appex/" in n and n.count("/") == 4:
            sig_info(z.read(n), n.split("/")[-1] + " (appex)")
