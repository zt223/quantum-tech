"""注入自研 dylib 到抖音 IPA — 验证签名已剥离后再注入"""
import struct, zipfile, os, sys

DYLIB = r"D:\quantum-tech\ios-dylib\artifacts\VCamLocalVideoV2_13_stream_base.dylib"
SRC_IPA = r"D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa"
OUT_IPA = r"D:\quantum-tech\output\量子科技_抖音_LZKJ自研v5.ipa"
TARGET = "Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib"


def get_slices(d):
    if struct.unpack(">I", d[:4])[0] != 0xCAFEBABE:
        return [("thin", d)]
    n = struct.unpack(">I", d[4:8])[0]
    out = []
    for i in range(n):
        ct, cs, off, sz, al = struct.unpack(">iiIII", d[8+i*20:8+i*20+20])
        sub = cs & 0xFFFFFFFF
        name = "arm64e" if sub == 0x80000002 else "arm64"
        out.append((name, d[off:off+sz]))
    return out


def check_slice(s):
    """返回 (has_sig, id_dylib, ncmds)"""
    ncmds = struct.unpack("<I", s[16:20])[0]
    off, has_sig, dylib_id = 32, False, None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack("<II", s[off:off+8])
        if cmd == 0x1D:
            has_sig = True
        elif cmd == 0xD:
            no = struct.unpack("<I", s[off+8:off+12])[0]
            dylib_id = s[off+no:off+cmdsize].split(b"\x00")[0].decode()
        off += cmdsize
    return has_sig, dylib_id, ncmds


d = open(DYLIB, "rb").read()
print(f"文件: {os.path.basename(DYLIB)}  {len(d)/1024:.1f} KB")

ok = True
for name, s in get_slices(d):
    has_sig, dylib_id, ncmds = check_slice(s)
    sig_str = "❌ 有签名" if has_sig else "✅ 无签名"
    id_ok = dylib_id == "/usr/lib/VCamLocalVideoV2_13_stream_base.dylib"
    id_str = "✅" if id_ok else f"❌ {dylib_id}"
    # 检查是否只有 arm64（无 arm64e）
    arch_ok = name == "arm64" or name == "thin"
    arch_str = "✅" if arch_ok else f"❌ {name} (arm64e PAC 问题!)"
    print(f"  {name}: {sig_str}  ID={id_str}  arch={arch_str}  ncmds={ncmds}")
    if has_sig or not id_ok or not arch_ok:
        ok = False

if not ok:
    print("\n❌ 验证不通过，不注入")
    sys.exit(1)

print("\n✅ 验证通过（无签名 + ID 对齐原件）")
print("注入中...")

with zipfile.ZipFile(SRC_IPA) as zin, zipfile.ZipFile(OUT_IPA, "w", zipfile.ZIP_DEFLATED) as zout:
    hit = False
    for item in zin.infolist():
        data = zin.read(item.filename)
        if item.filename == TARGET:
            zout.writestr(item, d)
            hit = True
        else:
            zout.writestr(item, data)
print(f"  替换 {os.path.basename(TARGET)}: {hit}")
print(f"  输出: {OUT_IPA}  ({os.path.getsize(OUT_IPA)/1024/1024:.1f} MB)")
