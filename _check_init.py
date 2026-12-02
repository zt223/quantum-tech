import struct, os

def check_init(filepath, label):
    data = open(filepath, 'rb').read()
    magic = struct.unpack('>I', data[0:4])[0]
    if magic == 0xCFFAEDFE:  # big-endian arm64
        endian = '>'
    elif magic == 0xFEEDFACF:  # little-endian arm64 (我们的)
        endian = '<'
    else:
        print(f'{label}: unknown magic 0x{magic:x}')
        return
    
    print(f'\n{"="*60}')
    print(f'{label}')
    print(f'{"="*60}')
    print(f'size={len(data)/1024:.1f}KB  endian={endian}  magic=0x{magic:x}')
    
    ncmds = struct.unpack(f'{endian}I', data[16:20])[0]
    off = 32
    for i in range(ncmds):
        cmd, cmdsize = struct.unpack(f'{endian}II', data[off:off+8])
        # LC_SEGMENT_64 = 0x19 里找 __mod_init_func 段
        if cmd == 0x19:
            seg_name = data[off+8:off+24].split(b'\0')[0].decode('ascii', 'replace')
            nsects = struct.unpack(f'{endian}I', data[off+64:off+68])[0]
            sect_off = off + 72
            for j in range(nsects):
                if sect_off + 80 > off + cmdsize:
                    break
                sectname = data[sect_off:sect_off+16].split(b'\0')[0].decode('ascii', 'replace')
                segname2 = data[sect_off+16:sect_off+32].split(b'\0')[0].decode('ascii', 'replace')
                sect_size = struct.unpack(f'{endian}Q', data[sect_off+48:sect_off+56])[0]
                sect_type = struct.unpack(f'{endian}I', data[sect_off+68:sect_off+72])[0]
                
                if 'mod_init' in sectname or 'mod_term' in sectname or 'init_array' in sectname or 'func_start' in sectname or 'func_end' in sectname:
                    print(f'  ✅ SECTION {segname2}.{sectname}  type=0x{sect_type:x}  size={sect_size}')
                
                sect_off += 80
        off += cmdsize

check_init(r'D:\四海\vcam3.8.26.dylib.arm64', '原版四海 VCam 3.8.26 arm64 thin')

# 我们的 v19
import zipfile
with zipfile.ZipFile(r'D:\quantum-tech\output\量子科技_抖音_LZKJ自研v19.ipa') as z:
    d = z.read('Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib')
open('output/_v19_check.dylib', 'wb').write(d)
check_init('output/_v19_check.dylib', '我们的 v19')
os.remove('output/_v19_check.dylib')
