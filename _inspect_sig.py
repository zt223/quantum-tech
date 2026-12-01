import zipfile, sys, os

paths = [
    r"D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa",
    r"D:\quantum-tech\output\量子科技_抖音_LZKJ自研.ipa",
]

for p in paths:
    print("=" * 70)
    print(os.path.basename(p), f"{os.path.getsize(p)/1024/1024:.1f} MB")
    with zipfile.ZipFile(p) as z:
        names = z.namelist()
        print(f"  条目总数: {len(names)}")

        sig = [n for n in names if "_CodeSignature" in n]
        scinfo = [n for n in names if "SC_Info" in n]
        prov = [n for n in names if n.lower().endswith(".mobileprovision")]
        print(f"  _CodeSignature 条目: {len(sig)}")
        for s in sig[:6]:
            print(f"     {s}")
        print(f"  SC_Info 条目: {len(scinfo)}")
        print(f"  mobileprovision: {prov}")

        # 目录条目是否以 / 结尾
        dirs = [n for n in names if n.endswith("/")]
        print(f"  目录条目: {len(dirs)}")

        # 看主二进制大小
        for n in names:
            if n == "Payload/Aweme.app/Aweme":
                info = z.getinfo(n)
                print(f"  主二进制: {info.file_size/1024/1024:.1f} MB, compress_type={info.compress_type}, "
                      f"external_attr=0x{info.external_attr:08X}, create_system={info.create_system}")

        # 看 VCam dylib 条目属性
        for n in names:
            if n.endswith("VCamLocalVideoV2_13_stream_base.dylib"):
                info = z.getinfo(n)
                print(f"  VCam条目: {info.file_size/1024:.0f} KB, compress_type={info.compress_type}, "
                      f"external_attr=0x{info.external_attr:08X}, create_system={info.create_system}")
