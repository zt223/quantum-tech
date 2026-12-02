"""简单直接搜原版关键字符串"""
data = open(r'D:\四海\vcam3.8.26.dylib.extracted','rb').read()

# 1. dlopen / dlsym 调用（原版 LoadControl 靠这个加载 VCam）
print('=== dlopen / dlsym 相关 ===')
for s in [b'dlopen', b'dlsym', b'DYLD_INSERT_LIBRARIES', b'LoadMarker', b'loadMarker',
          b'VCamLocalVideoV2LoadMarker', b'handleForPlugin', b'LoadControl']:
    idx = data.find(s)
    if idx >= 0:
        ctx = data[max(0,idx-20):idx+len(s)+30]
        readable = ''.join(chr(b) if 32<=b<127 else '.' for b in ctx)
        print('  ✅ %s @ 0x%x  %s' % (s.decode(), idx, readable))
    else:
        print('  ❌ %s' % s.decode())

# 2. ObjC 类名：完整的 VCamForwardedOutputState 附近的方法名
print('\n=== VCamForwardedOutputState 类 ===')
idx = data.find(b'VCamForwardedOutputState')
if idx >= 0:
    ctx = data[idx:idx+1024]
    import re
    # 找所有 cstring 名字
    matches = re.findall(b'[A-Za-z_][A-Za-z0-9_]{3,60}', ctx)
    for m in matches[:30]:
        print('  ' + m.decode('ascii','replace'))

# 3. method_setImplementation / class_replaceMethod 等
print('\n=== Method hook API ===')
for s in [b'method_setImplementation', b'class_replaceMethod', b'method_exchangeImplementations',
          b'class_addMethod', b'MSHookMessageEx', b'fishhook', b'objc_msgSend_stret']:
    idx = data.find(s)
    print('  %-40s %s' % (s.decode(), ('✅ @ 0x%x'%idx) if idx>=0 else '❌'))

# 4. 找所有 didOutput 相关的 ObjC selector 名字
print('\n=== didOutput selectors ===')
idx = 0
while True:
    idx = data.find(b'didOutput', idx)
    if idx < 0: break
    ctx = data[max(0,idx-30):idx+60]
    sel = ''.join(chr(b) if 32<=b<127 else '' for b in ctx)
    if ':' in sel or 'captureOutput' in sel:
        print('  @ 0x%x: %s' % (idx, sel.strip()))
    idx += 1

# 5. 我们之前用的路径策略
print('\n=== 原版 dylib 用的 install_name ===')
import struct
magic = struct.unpack('<I', data[:4])[0]
print('magic: 0x%x' % magic)
# 直接搜 LC_ID_DYLIB
ncmds = struct.unpack('<I', data[16:20])[0]
off = 32
for i in range(ncmds):
    cmd, cs = struct.unpack('<II', data[off:off+8])
    if cmd in [0xD, 0xC, 0x1C]:
        no = struct.unpack('<I', data[off+8:off+12])[0]
        if cmd == 0x1C:
            p = data[off+8:off+cs].split(b'\0')[0].decode('latin1','replace')
            print('  LC_RPATH: ' + p)
        elif cmd in [0xC, 0xD]:
            p = data[off+no:off+cs].split(b'\0')[0].decode('latin1','replace')
            print('  %s: %s' % ('LC_ID_DYLIB' if cmd==0xD else 'LC_LOAD_DYLIB', p))
    off += cs
