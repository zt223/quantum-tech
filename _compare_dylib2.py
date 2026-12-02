import zipfile, struct, os

def parse_macho(filepath, label, data=None):
    if data is None:
        data = open(filepath, 'rb').read()
    
    magic = struct.unpack('>I', data[0:4])[0]  # arm64 magic 是 big-endian
    arch = 'arm64' if magic == 0xFEEDFACF else f'unknown(0x{magic:x})'
    
    print(f'\n{"="*60}')
    print(f'{label}')
    print(f'{"="*60}')
    print(f'大小: {len(data)/1024:.1f} KB, magic=0x{magic:x}, arch={arch}')
    
    # arm64 Mach-O header 大小 32 字节
    ncmds = struct.unpack('>I', data[16:20])[0]
    off = 32
    
    print(f'\nLoad commands ({ncmds}):')
    has_ctor = False
    has_cxx_init = False
    for i in range(ncmds):
        cmd, cmdsize = struct.unpack('>II', data[off:off+8])
        
        name_map = {
            0xC: 'LC_LOAD_DYLIB',
            0xD: 'LC_ID_DYLIB',
            0x1C: 'LC_RPATH',
            0x15: 'LC_LOAD_WEAK_DYLIB',
            0x80000008: 'LC_MAIN',
            0x16: 'LC_ENCRYPTION_INFO',
            0x21: 'LC_ENCRYPTION_INFO_64',
        }
        cmd_name = name_map.get(cmd, f'LC_{cmd}')
        
        extra = ''
        if cmd == 0xC or cmd == 0xD or cmd == 0x15:
            no = struct.unpack('>I', data[off+8:off+12])[0]
            path = data[off+no:off+cmdsize].split(b'\0')[0].decode('ascii', 'replace')
            extra = f' "{path}"'
        elif cmd == 0x1C:
            no = struct.unpack('>I', data[off+8:off+12])[0]
            path = data[off+no:off+cmdsize].split(b'\0')[0].decode('ascii', 'replace')
            extra = f' "{path}"'
        
        if cmdsize > 0:
            print(f'  [{i:2d}] 0x{cmd:08X} {cmd_name} (size={cmdsize}){extra}')
        off += cmdsize
    
    # 检查 constructor 相关
    print(f'\n关键字符串扫描:')
    search_terms = [b'__mod_init_func', b'__DATA,__mod_init_func', 
                    b'constructor', b'destructor', b'__cxa_atexit',
                    b'+load', b'+initialize', 
                    b'VCamLocalVideoV2LoadMarker', b'lzkj']
    for term in search_terms:
        idx = data.find(term)
        if idx >= 0:
            context = data[idx:idx+min(40, len(data)-idx)].decode('latin1', 'replace')
            print(f'  ✅ 找到 "{term.decode()}" at 0x{idx:x}: {context}')

# 原版四海
parse_macho(r'D:\四海\vcam3.8.26.dylib', '原版四海 VCam 3.8.26.dylib (31 MB)')

# 我们的 v19
with zipfile.ZipFile(r'D:\quantum-tech\output\量子科技_抖音_LZKJ自研v19.ipa') as z:
    d = z.read('Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib')
parse_macho(None, '我们的 v19 自研 dylib', data=d)
