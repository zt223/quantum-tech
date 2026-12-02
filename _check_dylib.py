"""检查 dylib sections + load commands"""
import struct

def check_dylib(path):
    data = open(path, 'rb').read()
    print(f'=== {path} ({len(data)//1024} KB) ===')
    
    # Magic
    magic = struct.unpack('<I', data[:4])[0]
    print(f'magic: 0x{magic:x}')
    if magic == 0xbebafeca:
        print('  FAT binary! 解 arm64 slice...')
        n = struct.unpack('>I', data[4:8])[0]
        arch_off = 8
        for i in range(n):
            ct, cs2, off2, size, _ = struct.unpack('>IIIII', data[arch_off:arch_off+20])
            if ct == 0x100000C:
                data = data[off2:off2+size]
                print(f'  arm64 slice @ 0x{off2:x} size={size//1024}KB')
                break
            arch_off += 20
    
    # LC commands
    ncmds = struct.unpack('<I', data[16:20])[0]
    off = 32
    sections = []
    has_mod_init = False
    has_init_offsets = False
    has_lznlcls = False
    
    for i in range(ncmds):
        cmd, cs = struct.unpack('<II', data[off:off+8])
        
        if cmd == 0x19:  # LC_SEGMENT_64
            seg = data[off+8:off+24].split(b'\0')[0].decode('latin1','replace')
            nsects = struct.unpack('<I', data[off+64:off+68])[0]
            soff = off + 72
            for j in range(nsects):
                sn = data[soff:soff+16].split(b'\0')[0].decode('latin1','replace')
                seg2 = data[soff+16:soff+32].split(b'\0')[0].decode('latin1','replace')
                sz = struct.unpack('<Q', data[soff+48:soff+56])[0]
                addr = struct.unpack('<Q', data[soff+32:soff+40])[0]
                file_off = struct.unpack('<I', data[soff+40:soff+44])[0]
                sections.append((seg2, sn, addr, sz, file_off))
                
                mark = ''
                if 'init_func' in sn:
                    mark = ' ← CONSTRUCTOR'
                    has_mod_init = True
                if 'init_offsets' in sn:
                    mark = ' ← init_offsets'
                    has_init_offsets = True
                if 'nlclslist' in sn:
                    mark = ' ← __objc_nlclslist'
                    has_lznlcls = True
                if 'sub' in sn or 'stubs' in sn:
                    mark = ''
                if mark or sz > 0:
                    print(f'  {seg2}.{sn}  addr=0x{addr:x} sz=0x{sz:x}{mark}')
                soff += 80
        
        elif cmd == 0xD:  # LC_ID_DYLIB
            no = struct.unpack('<I', data[off+8:off+12])[0]
            p = data[off+no:off+cs].split(b'\0')[0].decode('latin1','replace')
            print(f'  LC_ID_DYLIB: {p}')
        elif cmd == 0xC:
            no = struct.unpack('<I', data[off+8:off+12])[0]
            p = data[off+no:off+cs].split(b'\0')[0].decode('latin1','replace')
            print(f'  LC_LOAD_DYLIB: {p}')
        
        off += cs
    
    print(f'\n  __mod_init_func: {has_mod_init}')
    print(f'  __init_offsets: {has_init_offsets}')
    print(f'  __objc_nlclslist: {has_lznlcls}')
    
    # 搜关键字符串
    print(f'\n  constructor log: {"YES" if b"v19 \\xe5\\x90\\xaf\\xe5\\x8a\\xa8" in data or b"v19" in data else "NO"}')
    print(f'  +load class LZKJLoadHookTrigger: {"YES" if b"LZKJLoadHookTrigger" in data else "NO"}')
    print(f'  VCamHookState: {"YES" if b"VCamHookState" in data else "NO"}')
    print(f'  VCamLocalVideoV2LoadMarker: {"YES" if b"VCamLocalVideoV2LoadMarker" in data else "NO"}')
    print()

check_dylib(r'D:\quantum-tech\v23_tmp\VCamLocalVideoV2_13_stream_base.dylib')
check_dylib(r'D:\quantum-tech\ios-dylib\artifacts\VCamLocalVideoV2_13_stream_base.dylib')
check_dylib(r'D:\四海\vcam3.8.26.dylib.extracted')
