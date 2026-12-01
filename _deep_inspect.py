import zipfile, plistlib, struct, os, re

IPA = r"D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa"

LC_NAMES = {0xC: "LC_LOAD_DYLIB", 0x8000001F: "LC_LOAD_WEAK_DYLIB",
            0xD: "LC_ID_DYLIB", 0x1D: "LC_CODE_SIGNATURE",
            0x32: "LC_BUILD_VERSION", 0x24: "LC_VERSION_MIN_IPHONEOS"}


def parse_macho(d, label):
    magic = struct.unpack("<I", d[:4])[0]
    print(f"\n--- {label} ---")
    if magic != 0xFEEDFACF:
        print(f"  非 arm64 Mach-O (magic=0x{magic:X})")
        return
    cputype, cpusub, ftype, ncmds, sizecmds, flags, _ = struct.unpack("<iiIIIII", d[4:32])
    print(f"  filetype={ftype} ncmds={ncmds}")
    off = 32
    deps = []
    has_sig = False
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack("<II", d[off:off+8])
        if cmd in (0xC, 0x8000001F):
            nameoff = struct.unpack("<I", d[off+8:off+12])[0]
            s = d[off+nameoff:off+cmdsize].split(b"\0")[0].decode("utf-8", "replace")
            deps.append(s)
        elif cmd == 0x1D:
            has_sig = True
        off += cmdsize
    print(f"  LC_CODE_SIGNATURE: {'有' if has_sig else '无'}")
    for s in deps:
        mark = "  <<<" if ("VCam" in s or "LoadControl" in s or "substrate" in s) else ""
        print(f"    {s}{mark}")


with zipfile.ZipFile(IPA) as z:
    names = z.namelist()

    pl = plistlib.loads(z.read("Payload/Aweme.app/Info.plist"))
    print("Info.plist:")
    print("  CFBundleExecutable :", pl.get("CFBundleExecutable"))
    print("  CFBundleIdentifier :", pl.get("CFBundleIdentifier"))
    print("  CFBundleVersion    :", pl.get("CFBundleVersion"))

    aweme = z.read("Payload/Aweme.app/Aweme")
    parse_macho(aweme, "主二进制 Aweme")

    # CodeResources 是否存在
    cr = [n for n in names if n.endswith("_CodeSignature/CodeResources")]
    print(f"\nCodeResources 文件数: {len(cr)}")
    for c in cr[:5]:
        print("  ", c, z.getinfo(c).file_size, "bytes")

    # 主 app 的 CodeResources 是否提到 VCam
    main_cr = "Payload/Aweme.app/_CodeSignature/CodeResources"
    if main_cr in names:
        txt = z.read(main_cr).decode("utf-8", "replace")
        print(f"\n主 CodeResources 提及 VCam: {'VCamLocalVideo' in txt}")
        print(f"主 CodeResources 大小: {len(txt)} bytes")
    else:
        print("\n主 app 无 _CodeSignature/CodeResources")

    # Frameworks 目录结构
    fws = sorted(set(n.split("/")[3] for n in names
                     if n.startswith("Payload/Aweme.app/Frameworks/") and len(n.split("/")) > 3))
    print(f"\nFrameworks 内部条目 ({len(fws)}):")
    for f in fws[:20]:
        print("   ", f)
