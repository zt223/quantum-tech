"""Patch dylib LC_ID_DYLIB install_name"""
import struct, os

SRC = r'D:\quantum-tech\output\v20_dylib\lzkj-vcam\VCamLocalVideoV2_13_stream_base.dylib'
DST = r'D:\quantum-tech\output\v21_dylib\lzkj_vcam_patched.dylib'

with open(SRC, 'rb') as f:
    d = bytearray(f.read())

OLD_INSTALL_NAME = b'/usr/lib/VCamLocalVideoV2_13_stream_base.dylib'
NEW_INSTALL_NAME = b'@rpath/lzkj_vcam.dylib'

# Patch LC_ID_DYLIB in Mach-O header
ncmds = struct.unpack('<I', d[16:20])[0]
cmd_off = 32
patched = False

for i in range(ncmds):
    cmd, cmdsize = struct.unpack('<II', d[cmd_off:cmd_off+8])
    if cmd == 0xD:  # LC_ID_DYLIB
        no = struct.unpack('<I', d[cmd_off+8:cmd_off+12])[0]
        cur_name_raw = d[cmd_off+no:cmd_off+cmdsize]
        cur_name = cur_name_raw.split(b'\0')[0]
        print(f'LC_ID_DYLIB found: cmdsize={cmdsize}, no={no}')
        print(f'  Current: {cur_name}')
        
        name_space = cmdsize - no
        new_with_null = NEW_INSTALL_NAME + b'\0' * (name_space - len(NEW_INSTALL_NAME))
        d[cmd_off+no:cmd_off+cmdsize] = new_with_null
        patched = True
        
        # 验证
        verify = d[cmd_off+no:cmd_off+cmdsize].split(b'\0')[0]
        print(f'  Patched: {verify}')
        break
    cmd_off += cmdsize

if not patched:
    print('❌ LC_ID_DYLIB not found!')
    exit(1)

# 也 patch 字符串表里所有引用（如果有的话）
# 只需要 LC_ID_DYLIB 改了就行，dyld 按这个加载

os.makedirs(os.path.dirname(DST), exist_ok=True)
with open(DST, 'wb') as f:
    f.write(d)
print(f'\n✅ Saved: {DST} ({len(d):,} bytes)')
