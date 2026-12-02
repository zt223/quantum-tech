"""v24 —— 路径全改 @executable_path / @loader_path
v21 黑屏根因：用了 @rpath/lzkj_vcam.dylib 但主 binary 没有 LC_RPATH！
dyld 直接拒绝加载 → constructor 不跑 → 黑屏

修复：
  主 binary LC_LOAD_DYLIB: @executable_path/Frameworks/lzkj_vcam.dylib
  dylib   LC_ID_DYLIB:    @loader_path/lzkj_vcam.dylib
"""
import zipfile, struct, os

IPA = r'D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa'
V23_DYLIB = r'D:\quantum-tech\v23_tmp\VCamLocalVideoV2_13_stream_base.dylib'
OUT = r'D:\quantum-tech\output\量子科技_抖音_LZKJ自研v24.ipa'

# 关键：不用 @rpath！用 @executable_path 和 @loader_path
DYLIB_ID   = '@loader_path/lzkj_vcam.dylib'
LOAD_PATH  = '@executable_path/Frameworks/lzkj_vcam.dylib'
TARGET_OLD = '/usr/lib/swift/libswift_Concurrency.dylib'
REMOVE = [
    'Payload/Aweme.app/Frameworks/LoadControl.dylib',
    'Payload/Aweme.app/Frameworks/libsubstrate.dylib',
    'Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib',
]

# 1. patch dylib LC_ID_DYLIB
with open(V23_DYLIB,'rb') as f:
    dylib = bytearray(f.read())

ncmds = struct.unpack('<I', dylib[16:20])[0]
off = 32
patched_id = False
for i in range(ncmds):
    cmd, cs = struct.unpack('<II', dylib[off:off+8])
    if cmd == 0xD:
        no = struct.unpack('<I', dylib[off+8:off+12])[0]
        old = dylib[off+no:off+cs].split(b'\0')[0].decode('latin1','replace')
        dylib[off+no:off+cs] = b'\0' * cs
        nb = DYLIB_ID.encode('ascii') + b'\0'
        assert len(nb) <= cs, 'new path too long! need %d have %d' % (len(nb), cs)
        dylib[off+no:off+no+len(nb)] = nb
        print('dylib LC_ID_DYLIB: %s -> %s' % (old, DYLIB_ID))
        patched_id = True
        break
    off += cs
assert patched_id, 'LC_ID_DYLIB not found!'

# 2. 主 binary LC_LOAD_DYLIB
with zipfile.ZipFile(IPA,'r') as z:
    main = bytearray(z.read('Payload/Aweme.app/Aweme'))
    items = z.infolist()
    data = {i.filename: z.read(i.filename) for i in items}

ncmds = struct.unpack('<I', main[16:20])[0]
off = 32
patched_load = False
for i in range(ncmds):
    cmd, cs = struct.unpack('<II', main[off:off+8])
    if cmd == 0xC:
        no = struct.unpack('<I', main[off+8:off+12])[0]
        nm = main[off+no:off+cs].split(b'\0')[0].decode('latin1','replace')
        if nm == TARGET_OLD:
            main[off+no:off+cs] = b'\0' * cs
            nb = LOAD_PATH.encode('ascii') + b'\0'
            assert len(nb) <= cs, 'LOAD path too long! need %d have %d' % (len(nb), cs)
            main[off+no:off+no+len(nb)] = nb
            print('main LC_LOAD_DYLIB: %s -> %s' % (nm, LOAD_PATH))
            patched_load = True
            break
    off += cs
assert patched_load, 'TARGET_OLD LC_LOAD_DYLIB not found!'

# 3. repack
rm = set(REMOVE)
with zipfile.ZipFile(OUT,'w',zipfile.ZIP_DEFLATED,compresslevel=9) as zout:
    for it in items:
        if it.filename in rm:
            print('  del: ' + os.path.basename(it.filename))
            continue
        zout.writestr(it, bytes(main) if it.filename == 'Payload/Aweme.app/Aweme' else data[it.filename])
    ni = zipfile.ZipInfo('Payload/Aweme.app/Frameworks/lzkj_vcam.dylib')
    ni.compress_type = zipfile.ZIP_DEFLATED
    ni.external_attr = 0o100755<<16
    zout.writestr(ni, bytes(dylib))

print('\nDONE: %s (%.1f MB)' % (OUT, os.path.getsize(OUT)/1024/1024))

# 4. verify both patches
with zipfile.ZipFile(OUT) as z:
    # main
    m = z.read('Payload/Aweme.app/Aweme')
    ncmds = struct.unpack('<I', m[16:20])[0]
    off = 32
    print('\n--- verify main binary ---')
    for i in range(ncmds):
        cmd, cs = struct.unpack('<II', m[off:off+8])
        if cmd == 0xC:
            no = struct.unpack('<I', m[off+8:off+12])[0]
            p = m[off+no:off+cs].split(b'\0')[0].decode('latin1','replace')
            if 'lzkj' in p:
                print('  LC_LOAD_DYLIB: ' + p + '  ✅')
        off += cs
    # dylib
    rd = z.read('Payload/Aweme.app/Frameworks/lzkj_vcam.dylib')
    ncmds = struct.unpack('<I', rd[16:20])[0]
    off = 32
    for i in range(ncmds):
        cmd, cs = struct.unpack('<II', rd[off:off+8])
        if cmd == 0xD:
            no = struct.unpack('<I', rd[off+8:off+12])[0]
            p = rd[off+no:off+cs].split(b'\0')[0].decode('latin1','replace')
            print('dylib LC_ID_DYLIB: ' + p + '  ✅')
        off += cs
    print('dylib size: %.1f KB' % (len(rd)/1024))
    print('  VCamHookState:   %s' % ('YES' if b'VCamHookState' in rd else 'NO'))
    print('  +load class:     %s' % ('YES' if b'LZKJLoadHookTrigger' in rd else 'NO'))
