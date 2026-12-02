import zipfile, struct, subprocess, os

# 原版四海 VCam dylib
DYLIB_ORIG = r'D:\四海\vcam3.8.26.dylib'
# 我们 v19 的 dylib
IPA_V19 = r'D:\quantum-tech\output\量子科技_抖音_LZKJ自研v19.ipa'

def analyze_dylib(filepath, label):
    print(f'\n{"="*60}')
    print(f'{label}: {os.path.basename(filepath)}')
    print(f'{"="*60}')
    data = open(filepath, 'rb').read()
    
    magic = struct.unpack('<I', data[0:4])[0]
    arch = 'arm64' if magic == 0xFEEDFACF else ('arm64e' if magic == 0xFEEDFACF else f'unknown(0x{magic:x})')
    print(f'Size: {len(data)/1024:.1f} KB, arch: {arch}')
    
    ncmds = struct.unpack('<I', data[16:20])[0]
    off = 32
    has_ctor = False
    has_termin = False
    has_loadcmds_dyld = False
    for i in range(ncmds):
        cmd, cmdsize = struct.unpack('<II', data[off:off+8])
        
        if cmd == 0x15:  # LC_LOAD_DYLIB
            no = struct.unpack('<I', data[off+8:off+12])[0]
            name = data[off+no:off+cmdsize].split(b'\0')[0].decode('ascii', 'replace')
            print(f'  LC_LOAD_DYLIB: "{name}"')
        elif cmd == 0x1C:  # LC_RPATH
            no = struct.unpack('<I', data[off+8:off+12])[0]
            path = data[off+no:off+cmdsize].split(b'\0')[0].decode('ascii', 'replace')
            print(f'  LC_RPATH: "{path}"')
        elif cmd == 0xD:  # LC_ID_DYLIB
            no = struct.unpack('<I', data[off+8:off+12])[0]
            name = data[off+no:off+cmdsize].split(b'\0')[0].decode('ascii', 'replace')
            print(f'  LC_ID_DYLIB: "{name}"')
        elif cmd == 0x80000008:  # LC_MAIN (iOS executable entry)
            print(f'  LC_MAIN (0x80000008) — 有 main entry')
        elif cmd == 0x12:  # LC_CODE_SIGNATURE
            print(f'  LC_CODE_SIGNATURE — 有签名')
        elif cmd == 0x16:  # LC_ENCRYPTION_INFO
            print(f'  LC_ENCRYPTION_INFO — 有加密')
        
        # constructor / initializer check (__DATA,__mod_init_func)
        # section 类型在 LC_SEGMENT_64 里
        off += cmdsize
    
    # 查有没有 constructor 标记（搜索 __mod_init_func 或 constructor symbol）
    if b'__mod_init_func' in data:
        print(f'  ✅ 有 __mod_init_func 段（constructor 函数表）')
    if b'__attribute__((constructor' in data or b'constructor' in data[:10000]:
        print(f'  ✅ 可能有 constructor attribute')
    if b'+load' in data:
        print(f'  ✅ 包含 +load 实现字符串')

analyze_dylib(DYLIB_ORIG, '原版四海 VCam 3.8.26')

# 我们的 v19 dylib
with zipfile.ZipFile(IPA_V19) as z:
    dylib_data = z.read('Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib')
    tmp = 'output/v19_temp_analyze.dylib'
    open(tmp, 'wb').write(dylib_data)
    analyze_dylib(tmp, '我们的 v19 自研 dylib')
os.remove(tmp)
