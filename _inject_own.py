"""把自研 dylib 注入抖音 IPA —— 替换四海 VCam 的位置（不新增文件、不改 Load Command）"""
import os
import sys
import zipfile

SRC_IPA = r"D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa"
OUT_IPA = r"D:\quantum-tech\output\量子科技_抖音_LZKJ自研.ipa"
TARGET_IN_IPA = "Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib"


def main(dylib_path: str) -> int:
    if not os.path.isfile(dylib_path):
        print(f"❌ dylib 不存在: {dylib_path}")
        return 1

    dylib = open(dylib_path, "rb").read()
    print(f"自研 dylib: {dylib_path}  ({len(dylib)/1024:.0f} KB)")
    print(f"源 IPA:     {SRC_IPA}")
    print(f"目标位置:   {TARGET_IN_IPA}")

    replaced = False
    os.makedirs(os.path.dirname(OUT_IPA), exist_ok=True)

    with zipfile.ZipFile(SRC_IPA, "r") as zin, \
         zipfile.ZipFile(OUT_IPA, "w", zipfile.ZIP_DEFLATED) as zout:
        for item in zin.infolist():
            data = zin.read(item.filename)
            if item.filename == TARGET_IN_IPA:
                zout.writestr(item, dylib)
                replaced = True
                print(f"  🔧 已替换: {item.filename}")
            else:
                zout.writestr(item, data)

    if not replaced:
        print("❌ IPA 里没找到目标 dylib 路径")
        return 2

    size_mb = os.path.getsize(OUT_IPA) / (1024 * 1024)
    print(f"\n✅ 输出: {OUT_IPA}  ({size_mb:.1f} MB)")

    with zipfile.ZipFile(OUT_IPA) as z:
        fws = [(os.path.basename(n), z.getinfo(n).file_size)
               for n in z.namelist() if "Frameworks/" in n and n.endswith(".dylib")]
        print("\nFrameworks:")
        for name, size in fws:
            tag = "  ← 自研" if name == os.path.basename(TARGET_IN_IPA) else ""
            print(f"  {name:45s} {size/1024:>8.0f} KB{tag}")
    return 0


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("用法: python _inject_own.py <liblzkj_vcam.dylib>")
        sys.exit(1)
    sys.exit(main(sys.argv[1]))
