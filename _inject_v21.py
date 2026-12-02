"""
v21 注入：彻底清除原版四海的 LoadControl + libsubstrate + VCam
只保留我们自研的 dylib，改名为 lzkj_vcam.dylib 避免冲突
"""
import zipfile, struct, os

# === 路径 ===
IPA = r'D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa'   # 原版四海注入版作 base
SELF_DYLIB = r'D:\quantum-tech\output\v20_dylib\lzkj-vcam\VCamLocalVideoV2_13_stream_base.dylib'  # 我们编的
OUT_IPA = r'D:\quantum-tech\output\量子科技_抖音_LZKJ自研v21.ipa'

# 新 install_name + 新文件名
NEW_DYLIB_INSTALL_NAME = '@rpath/lzkj_vcam.dylib'
NEW_DYLIB_FILENAME = 'lzkj_vcam.dylib'

# LC_LOAD_DYLIB 的 name 空间是 48 字节（原 libswift_Concurrency.dylib = 32 字节 + \0）
# '@rpath/lzkj_vcam.dylib' = 22 字节 + \0 = 23 字节 → 够！
TARGET_OLD = '/usr/lib/swift/libswift_Concurrency.dylib'

# === 要删掉的原版四海文件 ===
# LoadControl.dylib 会 dlopen VCamLocalVideoV2_13_stream_base.dylib（原版 VCam）
# libsubstrate.dylib 是原版 VCam 的 hook engine
# VCamLocalVideoV2_13_stream_base.dylib 原版 VCam（我们用自己的替换）
REMOVE_PATHS = [
    'Payload/Aweme.app/Frameworks/LoadControl.dylib',
    'Payload/Aweme.app/Frameworks/libsubstrate.dylib',
    'Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib',
]


def find_lc(d, cmd_target):
    ncmds = struct.unpack('<I', d[16:20])[0]
    off = 32
    out = []
    for i in range(ncmds):
        cmd, cmdsize = struct.unpack('<II', d[off:off+8])
        if cmd == cmd_target:
            out.append((off, cmdsize))
        off += cmdsize
    return out


def main():
    print("=" * 60)
    print("  v21 注入：彻底清除原版四海，只留自研 dylib")
    print("=" * 60)

    # 1. 解压 base IPA
    print(f"\n📥 Base IPA: {IPA} ({os.path.getsize(IPA)/1024/1024:.1f} MB)")
    with zipfile.ZipFile(IPA, 'r') as z:
        main_bin = bytearray(z.read('Payload/Aweme.app/Aweme'))
        all_items = z.infolist()
        all_data = {}
        for item in all_items:
            all_data[item.filename] = z.read(item.filename)

    print(f"主 binary: {len(main_bin):,} 字节")

    # 2. 找 LC_LOAD_DYLIB libswift_Concurrency
    target_off = None
    target_cmdsize = None
    target_name_off = None
    for off, cmdsize in find_lc(main_bin, 0xC):
        no = struct.unpack('<I', main_bin[off+8:off+12])[0]
        name = main_bin[off+no:off+cmdsize].split(b'\0')[0].decode('latin1', 'replace')
        if name == TARGET_OLD:
            target_off = off
            target_cmdsize = cmdsize
            target_name_off = no
            print(f"\n🎯 找到 {TARGET_OLD}: off=0x{off:x} cmdsize={cmdsize} name_off={no}")
            break

    if target_off is None:
        print("❌ 未找到目标 LC_LOAD_DYLIB")
        return

    # 3. 替换为新 install_name
    new_name_bytes = NEW_DYLIB_INSTALL_NAME.encode('ascii') + b'\0'
    name_space = target_cmdsize - target_name_off
    print(f"\n新 install_name: {NEW_DYLIB_INSTALL_NAME} ({len(new_name_bytes)} 字节, 空间 {name_space} 字节)")
    assert len(new_name_bytes) <= name_space, f"空间不够！"

    start = target_off + target_name_off
    end = target_off + target_cmdsize
    main_bin[start:end] = b'\0' * (end - start)
    main_bin[start:start+len(new_name_bytes)] = new_name_bytes

    # 验证
    no = struct.unpack('<I', main_bin[target_off+8:target_off+12])[0]
    check = main_bin[target_off+no:target_off+target_cmdsize].split(b'\0')[0].decode('ascii')
    assert check == NEW_DYLIB_INSTALL_NAME, f"验证失败: {check}"
    print(f"✅ LC_LOAD_DYLIB 已替换 → {NEW_DYLIB_INSTALL_NAME}")

    # 4. 读我们的 dylib
    with open(SELF_DYLIB, 'rb') as f:
        our_dylib = bytearray(f.read())
    print(f"\n🔩 自研 dylib: {len(our_dylib)/1024:.1f} KB")

    # 5. patch 我们 dylib 的 install_name（把 @rpath/VCamLocalVideoV2_13_stream_base.dylib 改成 @rpath/lzkj_vcam.dylib）
    old_install_name = b'@rpath/VCamLocalVideoV2_13_stream_base.dylib'
    new_install_name = NEW_DYLIB_INSTALL_NAME.encode('ascii')
    if old_install_name in our_dylib:
        idx = our_dylib.index(old_install_name)
        # 清空原来位置，写新 name（新 name 短很多，后面填 0）
        padded_new = new_install_name + b'\0' * (len(old_install_name) - len(new_install_name))
        our_dylib[idx:idx+len(old_install_name)] = padded_new
        print(f"✅ dylib install_name 已 patch → {NEW_DYLIB_INSTALL_NAME}")
    else:
        print(f"⚠️  未在 dylib 中找到旧 install_name，可能已经改过了")
        # 再找一次
        if NEW_DYLIB_INSTALL_NAME.encode('ascii') in our_dylib:
            print(f"   → 新 install_name 已存在，跳过 patch")

    # 6. 打包新 IPA
    print(f"\n📦 打包新 IPA → {OUT_IPA}")
    remove_set = set(REMOVE_PATHS)
    remove_set.add('Payload/Aweme.app/Frameworks/' + NEW_DYLIB_FILENAME)  # 防止重复

    count_removed = 0
    count_added = 0

    with zipfile.ZipFile(OUT_IPA, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as zout:
        for item in all_items:
            if item.filename in remove_set:
                print(f"  🗑️  删除原版: {os.path.basename(item.filename)}")
                count_removed += 1
                continue
            data = all_data[item.filename]
            if item.filename == 'Payload/Aweme.app/Aweme':
                zout.writestr(item, bytes(main_bin))
                print(f"  ✏️  替换主 binary (LC_LOAD_DYLIB)")
            else:
                zout.writestr(item, data)

        # 注入我们的 dylib（改了名字 + install_name）
        new_item = zipfile.ZipInfo('Payload/Aweme.app/Frameworks/' + NEW_DYLIB_FILENAME)
        new_item.compress_type = zipfile.ZIP_DEFLATED
        new_item.external_attr = 0o100755 << 16  # 可执行权限
        zout.writestr(new_item, bytes(our_dylib))
        print(f"  ➕  注入自研: {NEW_DYLIB_FILENAME}")
        count_added += 1

    sz_mb = os.path.getsize(OUT_IPA) / 1024 / 1024

    print()
    print("=" * 60)
    print(f"  ✅ v21 完成！删除 {count_removed} 个原版文件，注入 {count_added} 个自研")
    print(f"  📦 {OUT_IPA} ({sz_mb:.1f} MB)")
    print("=" * 60)
    print()
    print("清理掉的原版四海文件:")
    for p in REMOVE_PATHS:
        print(f"  - {os.path.basename(p)}")
    print(f"\n注入的自研: {NEW_DYLIB_FILENAME}")
    print(f"LC_LOAD_DYLIB 指向: {NEW_DYLIB_INSTALL_NAME}")
    print()


if __name__ == '__main__':
    main()
