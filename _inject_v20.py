import zipfile, struct, os

IPA = r'D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa'
DYLIB_PATH = '@rpath/VCamLocalVideoV2_13_stream_base.dylib'
TARGET_OLD = '/usr/lib/swift/libswift_Concurrency.dylib'
SELF_DYLIB = r'D:\quantum-tech\output\v20_dylib\lzkj-vcam\VCamLocalVideoV2_13_stream_base.dylib'
OUT_IPA = r'D:\quantum-tech\output\量子科技_抖音_LZKJ自研v20.ipa'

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

with zipfile.ZipFile(IPA) as z:
    main_bin = bytearray(z.read('Payload/Aweme.app/Aweme'))
    print(f'主 binary: {len(main_bin)} 字节')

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
        print(f'找到 {TARGET_OLD}: off=0x{off:x} cmdsize={cmdsize} name_off={no}')

if target_off is None:
    print('❌ 未找到目标 LC_LOAD_DYLIB')
    exit(1)

new_name = DYLIB_PATH.encode('ascii') + b'\0'
name_space = target_cmdsize - target_name_off
print(f'新路径 "{DYLIB_PATH}" = {len(new_name)} 字节, name 空间 {name_space} 字节')
assert len(new_name) <= name_space
start = target_off + target_name_off
end = target_off + target_cmdsize
main_bin[start:end] = b'\0' * (end - start)
main_bin[start:start+len(new_name)] = new_name
print(f'✅ 已替换 LC_LOAD_DYLIB')

with open(SELF_DYLIB, 'rb') as f:
    dylib_bytes = f.read()
print(f'自研 dylib: {len(dylib_bytes)/1024:.1f} KB')

with zipfile.ZipFile(IPA) as zin, zipfile.ZipFile(OUT_IPA, 'w', zipfile.ZIP_DEFLATED) as zout:
    for item in zin.infolist():
        data = zin.read(item.filename)
        if item.filename == 'Payload/Aweme.app/Aweme':
            zout.writestr(item, bytes(main_bin))
        elif item.filename == 'Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib':
            zout.writestr(item, dylib_bytes)
        else:
            zout.writestr(item, data)
sz_mb = os.path.getsize(OUT_IPA) / 1024 / 1024
print(f'✅ 产出: {OUT_IPA} ({sz_mb:.1f} MB)')
