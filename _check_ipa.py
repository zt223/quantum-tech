import zipfile, struct, os

IPA = r'D:\quantum-tech\output\量子科技_抖音_LZKJ自研v19.ipa'
DYLIB_NAME = 'Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib'

print(f'IPA 大小: {os.path.getsize(IPA)/1024/1024:.1f} MB')

with zipfile.ZipFile(IPA) as z:
    names = [n for n in z.namelist()]
    
    dylibs = [n for n in names if 'VCamLocalVideo' in n or 'vcam' in n.lower()]
    print(f'\n=== Dylib 文件 ===')
    for d in dylibs:
        info = z.getinfo(d)
        print(f'  {d} ({info.file_size/1024:.1f} KB)')
    
    main_bin = z.read('Payload/Aweme.app/Aweme')
    print(f'\n=== 主 binary ===')
    print(f'大小: {len(main_bin)} 字节')
    magic = struct.unpack('<I', main_bin[0:4])[0]
    arch = 'arm64' if magic == 0xFEEDFACF else 'unknown'
    print(f'Magic: 0x{magic:x} ({arch})')
    
    ncmds = struct.unpack('<I', main_bin[16:20])[0]
    print(f'Load commands: {ncmds}')
    
    print(f'\n=== 所有 LC_LOAD_DYLIB (cmd=0xC) ===')
    off = 32
    for i in range(ncmds):
        cmd, cmdsize = struct.unpack('<II', main_bin[off:off+8])
        if cmd == 0xC:
            no = struct.unpack('<I', main_bin[off+8:off+12])[0]
            name = main_bin[off+no:off+cmdsize].split(b'\0')[0].decode('latin1', 'replace')
            marker = '  <<< 我们的!' if 'VCam' in name else ''
            print(f'  [{i}] "{name}"{marker}')
        off += cmdsize

with zipfile.ZipFile(IPA) as z:
    dylib_data = z.read(DYLIB_NAME)
    print(f'\n=== dylib 检查 ===')
    print(f'大小: {len(dylib_data)/1024:.1f} KB')
    magic = struct.unpack('<I', dylib_data[0:4])[0]
    arch = 'arm64' if magic == 0xFEEDFACF else 'unknown'
    print(f'Magic: 0x{magic:x} ({arch})')
    
    ncmds = struct.unpack('<I', dylib_data[16:20])[0]
    print(f'Load commands: {ncmds}')
    
    off = 32
    for i in range(ncmds):
        cmd, cmdsize = struct.unpack('<II', dylib_data[off:off+8])
        if cmd == 0xD:
            no = struct.unpack('<I', dylib_data[off+8:off+12])[0]
            name = dylib_data[off+no:off+cmdsize].split(b'\0')[0].decode('ascii', 'replace')
            print(f'LC_ID_DYLIB: "{name}"')
        if cmd == 0x1C:
            no = struct.unpack('<I', dylib_data[off+8:off+12])[0]
            name = dylib_data[off+no:off+cmdsize].split(b'\0')[0].decode('ascii', 'replace')
            print(f'LC_RPATH: "{name}"')
        if cmd == 0xC:
            no = struct.unpack('<I', dylib_data[off+8:off+12])[0]
            name = dylib_data[off+no:off+cmdsize].split(b'\0')[0].decode('ascii', 'replace')
            print(f'LC_LOAD_DYLIB: "{name}"')
        off += cmdsize
