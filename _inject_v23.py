import zipfile, struct, os

IPA = r'D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa'
V23_DYLIB = r'D:\quantum-tech\v23_tmp\VCamLocalVideoV2_13_stream_base.dylib'
OUT = r'D:\quantum-tech\output\量子科技_抖音_LZKJ自研v23.ipa'
NEW_INSTALL_NAME = '@rpath/lzkj_vcam.dylib'
TARGET_OLD = '/usr/lib/swift/libswift_Concurrency.dylib'
REMOVE = [
    'Payload/Aweme.app/Frameworks/LoadControl.dylib',
    'Payload/Aweme.app/Frameworks/libsubstrate.dylib',
    'Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib',
]

with open(V23_DYLIB,'rb') as f:
    dylib = bytearray(f.read())

# patch LC_ID_DYLIB
ncmds = struct.unpack('<I', dylib[16:20])[0]
off = 32
for i in range(ncmds):
    cmd, cs = struct.unpack('<II', dylib[off:off+8])
    if cmd == 0xD:
        no = struct.unpack('<I', dylib[off+8:off+12])[0]
        dylib[off+no:off+cs] = b'\0'*cs
        nb = NEW_INSTALL_NAME.encode('ascii')+b'\0'
        dylib[off+no:off+no+len(nb)] = nb
        print('LC_ID_DYLIB patched -> ' + NEW_INSTALL_NAME)
        break
    off += cs

with zipfile.ZipFile(IPA,'r') as z:
    main_bin = bytearray(z.read('Payload/Aweme.app/Aweme'))
    items = z.infolist()
    data = {i.filename: z.read(i.filename) for i in items}

# patch LC_LOAD_DYLIB in main binary
ncmds = struct.unpack('<I', main_bin[16:20])[0]
off = 32
for i in range(ncmds):
    cmd, cs = struct.unpack('<II', main_bin[off:off+8])
    if cmd == 0xC:
        no = struct.unpack('<I', main_bin[off+8:off+12])[0]
        nm = main_bin[off+no:off+cs].split(b'\0')[0].decode()
        if nm == TARGET_OLD:
            main_bin[off+no:off+cs] = b'\0'*cs
            nb = NEW_INSTALL_NAME.encode('ascii')+b'\0'
            main_bin[off+no:off+no+len(nb)] = nb
            print('LC_LOAD_DYLIB patched -> ' + NEW_INSTALL_NAME)
            break
    off += cs

rm = set(REMOVE)
with zipfile.ZipFile(OUT,'w',zipfile.ZIP_DEFLATED,compresslevel=9) as zout:
    for it in items:
        if it.filename in rm:
            print('  del: ' + os.path.basename(it.filename))
            continue
        if it.filename == 'Payload/Aweme.app/Aweme':
            zout.writestr(it, bytes(main_bin))
        else:
            zout.writestr(it, data[it.filename])
    ni = zipfile.ZipInfo('Payload/Aweme.app/Frameworks/lzkj_vcam.dylib')
    ni.compress_type = zipfile.ZIP_DEFLATED
    ni.external_attr = 0o100755<<16
    zout.writestr(ni, bytes(dylib))

sz = os.path.getsize(OUT)/1024/1024
print('DONE: ' + OUT + ' (%.1f MB)' % sz)
with zipfile.ZipFile(OUT) as z:
    rd = z.read('Payload/Aweme.app/Frameworks/lzkj_vcam.dylib')
    print('dylib in IPA: %.1f KB' % (len(rd)/1024))
    print('  VCamHookState:   ' + ('YES' if b'VCamHookState' in rd else 'NO'))
    print('  LZKJLoadHookTrig: ' + ('YES' if b'LZKJLoadHookTrigger' in rd else 'NO'))
    print('  __objc_nlclslist: ' + ('YES' if b'objc_nlclslist' in rd else 'NO'))
