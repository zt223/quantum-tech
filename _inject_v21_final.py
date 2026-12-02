"""v21 final: 清原版 + 用 patch 后 install_name 的自研 dylib"""
import zipfile, struct, os

IPA = r'D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa'
SELF_DYLIB = r'D:\quantum-tech\output\v21_dylib\lzkj_vcam_patched.dylib'
OUT_IPA = r'D:\quantum-tech\output\量子科技_抖音_LZKJ自研v21.ipa'

NEW_INSTALL_NAME = '@rpath/lzkj_vcam.dylib'
TARGET_OLD = '/usr/lib/swift/libswift_Concurrency.dylib'

REMOVE_PATHS = [
    'Payload/Aweme.app/Frameworks/LoadControl.dylib',
    'Payload/Aweme.app/Frameworks/libsubstrate.dylib',
    'Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib',
]

with zipfile.ZipFile(IPA, 'r') as z:
    main_bin = bytearray(z.read('Payload/Aweme.app/Aweme'))
    all_items = z.infolist()
    all_data = {i.filename: z.read(i.filename) for i in all_items}

# 1. 替换 LC_LOAD_DYLIB
ncmds = struct.unpack('<I', main_bin[16:20])[0]
off = 32
for i in range(ncmds):
    cmd, cmdsize = struct.unpack('<II', main_bin[off:off+8])
    if cmd == 0xC:
        no = struct.unpack('<I', main_bin[off+8:off+12])[0]
        name = main_bin[off+no:off+cmdsize].split(b'\0')[0].decode('latin1','replace')
        if name == TARGET_OLD:
            start = off + no
            end = off + cmdsize
            main_bin[start:end] = b'\0' * (end - start)
            new_bytes = NEW_INSTALL_NAME.encode('ascii') + b'\0'
            main_bin[start:start+len(new_bytes)] = new_bytes
            print(f'✅ LC_LOAD_DYLIB: {TARGET_OLD} → {NEW_INSTALL_NAME}')
            break
    off += cmdsize

# 2. 读 patch 后 dylib
with open(SELF_DYLIB, 'rb') as f:
    our_dylib = f.read()
print(f'✅ 自研 dylib: {len(our_dylib)/1024:.1f} KB (LC_ID_DYLIB 已 patch 成 {NEW_INSTALL_NAME})')

# 3. 打包
remove_set = set(REMOVE_PATHS)
with zipfile.ZipFile(OUT_IPA, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as zout:
    for item in all_items:
        if item.filename in remove_set:
            print(f'  🗑️  删除原版: {os.path.basename(item.filename)}')
            continue
        data = all_data[item.filename]
        if item.filename == 'Payload/Aweme.app/Aweme':
            zout.writestr(item, bytes(main_bin))
            print(f'  ✏️  替换主 binary')
        else:
            zout.writestr(item, data)
    
    new_item = zipfile.ZipInfo('Payload/Aweme.app/Frameworks/lzkj_vcam.dylib')
    new_item.compress_type = zipfile.ZIP_DEFLATED
    new_item.external_attr = 0o100755 << 16
    zout.writestr(new_item, our_dylib)
    print(f'  ➕  注入 lzkj_vcam.dylib')

sz_mb = os.path.getsize(OUT_IPA) / 1024 / 1024
print(f'\n✅ v21 完成: {OUT_IPA} ({sz_mb:.1f} MB)')
print(f'\n最终 IPA 内容验证:')

# 验证
with zipfile.ZipFile(OUT_IPA) as z:
    dylibs = [n for n in z.namelist() if '.dylib' in n.lower() and 'Aweme.app' in n]
    for d in dylibs:
        name = os.path.basename(d)
        flag = ''
        if 'LoadControl' in name or 'libsubstrate' in name:
            flag = '❌ 原版！'
        elif 'lzkj' in name:
            flag = '✅ 自研'
        print(f'  {name:50s} {flag}')
    
    # 验证 dylib install_name
    raw = z.read('Payload/Aweme.app/Frameworks/lzkj_vcam.dylib')
    ncmds2 = struct.unpack('<I', raw[16:20])[0]
    co = 32
    for i in range(ncmds2):
        cmd, cs = struct.unpack('<II', raw[co:co+8])
        if cmd == 0xD:
            no = struct.unpack('<I', raw[co+8:co+12])[0]
            nm = raw[co+no:co+cs].split(b'\0')[0].decode()
            print(f'\n  ✅ lzkj_vcam.dylib LC_ID_DYLIB = {nm}')
        co += cs
