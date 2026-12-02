"""v22: 清原版 + GitHub Actions v22 dylib（带 +load）"""
import zipfile, struct, os

IPA = r'D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa'
V22_DYLIB_RAW = r'D:\quantum-tech\v22_tmp\VCamLocalVideoV2_13_stream_base.dylib'
V22_DYLIB_PATCHED = r'D:\quantum-tech\output\v22_dylib\lzkj_vcam_patched.dylib'
OUT_IPA = r'D:\quantum-tech\output\量子科技_抖音_LZKJ自研v22.ipa'

NEW_INSTALL_NAME = '@rpath/lzkj_vcam.dylib'
TARGET_OLD = '/usr/lib/swift/libswift_Concurrency.dylib'

REMOVE_PATHS = [
    'Payload/Aweme.app/Frameworks/LoadControl.dylib',
    'Payload/Aweme.app/Frameworks/libsubstrate.dylib',
    'Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib',
]

os.makedirs(os.path.dirname(V22_DYLIB_PATCHED), exist_ok=True)

# 1. patch LC_ID_DYLIB
with open(V22_DYLIB_RAW, 'rb') as f:
    dylib = bytearray(f.read())

ncmds = struct.unpack('<I', dylib[16:20])[0]
off = 32
patched = False
for i in range(ncmds):
    cmd, cmdsize = struct.unpack('<II', dylib[off:off+8])
    if cmd == 0xD:
        no = struct.unpack('<I', dylib[off+8:off+12])[0]
        old_name = dylib[off+no:off+cmdsize].split(b'\0')[0].decode('latin1','replace')
        start = off + no
        end = off + cmdsize
        dylib[start:end] = b'\0' * (end - start)
        new_bytes = NEW_INSTALL_NAME.encode('ascii') + b'\0'
        dylib[start:start+len(new_bytes)] = new_bytes
        print(f'✅ LC_ID_DYLIB: {old_name} → {NEW_INSTALL_NAME}')
        patched = True
        break
    off += cmdsize

assert patched, 'LC_ID_DYLIB not found!'
with open(V22_DYLIB_PATCHED, 'wb') as f:
    f.write(bytes(dylib))
print(f'✅ patched dylib: {len(dylib)/1024:.1f} KB')

# 2. inject
with zipfile.ZipFile(IPA, 'r') as z:
    main_bin = bytearray(z.read('Payload/Aweme.app/Aweme'))
    all_items = z.infolist()
    all_data = {i.filename: z.read(i.filename) for i in all_items}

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

remove_set = set(REMOVE_PATHS)
with zipfile.ZipFile(OUT_IPA, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as zout:
    for item in all_items:
        if item.filename in remove_set:
            print(f'  🗑️  删除原版: {os.path.basename(item.filename)}')
            continue
        data = all_data[item.filename]
        if item.filename == 'Payload/Aweme.app/Aweme':
            zout.writestr(item, bytes(main_bin))
        else:
            zout.writestr(item, data)
    
    new_item = zipfile.ZipInfo('Payload/Aweme.app/Frameworks/lzkj_vcam.dylib')
    new_item.compress_type = zipfile.ZIP_DEFLATED
    new_item.external_attr = 0o100755 << 16
    zout.writestr(new_item, bytes(dylib))

sz_mb = os.path.getsize(OUT_IPA) / 1024 / 1024
print(f'\n✅ v22 IPA: {OUT_IPA} ({sz_mb:.1f} MB)')

with zipfile.ZipFile(OUT_IPA) as z:
    raw = z.read('Payload/Aweme.app/Frameworks/lzkj_vcam.dylib')
    print(f'dylib in IPA: {len(raw)/1024:.1f} KB')
    print(f'  LZKJLoadHookTrigger: {"✅" if b"LZKJLoadHookTrigger" in raw else "❌"}')
    print(f'  __objc_nlclslist:     {"✅" if b"objc_nlclslist" in raw else "❌"}')
