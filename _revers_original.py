"""逆向原版 VCam3.8.26 dylib，找 didOutput / hook / original IMP 存储方式"""
import struct, os, zipfile

# 优先用 extracted，没有就用 dylib
candidates = [
    r'D:\四海\vcam3.8.26.dylib.extracted',
    r'D:\四海\vcam3.8.26.dylib',
]
data = None
for p in candidates:
    if os.path.exists(p):
        d = open(p,'rb').read()
        if d:
            data = d
            print('source: %s (%d bytes)' % (p, len(d)))
            break

if not data:
    print('no dylib found!')
    exit(1)

# 解 fat binary 拿 arm64
magic = struct.unpack('<I', data[:4])[0]
if magic == 0xbebafeca:
    n = struct.unpack('>I', data[4:8])[0]
    print('fat binary, %d archs' % n)
    arch_off = 8
    for i in range(n):
        cputype, cpusubtype, offset, size, align = struct.unpack('>IIIII', data[arch_off:arch_off+20])
        name = {0x100000C:'arm64',0xC:'armv7',0x1000007:'x86_64',0x7:'i386'}.get(cputype,'0x%x'%cputype)
        print('  arch: %s  offset=0x%x  size=%d' % (name, offset, size))
        if cputype == 0x100000C:
            data = data[offset:offset+size]
    arch_off += 20
else:
    print('thin binary, magic=0x%x' % magic)

print('final data size: %d KB' % (len(data)/1024))

# 搜关键类/方法/selector
keywords = [
    b'VCamReplacementController', b'VCamForwardedVideoDelegate', b'VCamForwardedOutputState',
    b'createReplacementForCameraSample', b'submitReplacementPixelBuffer', b'stopReplacement',
    b'knownCaptureDelegates', b'collectOutputsFromSession', b'refreshKnownOutputs',
    b'installHookForDeviceClass', b'VCamLocalVideoV2LoadMarker', b'VCamLocalVideoV2BuildInfo',
    b'MSHookMessageEx', b'hook_class_tree', b'setSampleBufferDelegate',
    b'AVCaptureSessionDidStartRunning', b'__mod_init_func',
    b'originalDidOutputIMP', b'VCamLocalVideoV2',
]

print('\n=== 类 / 方法 / 字符串 ===')
for kw in keywords:
    idx = data.find(kw)
    if idx >= 0:
        ctx = data[max(0,idx-30):idx+len(kw)+50]
        ctx_str = ''.join(chr(b) if 32<=b<127 else '.' for b in ctx)
        print('  ✅ %-45s @ 0x%06x  %s' % (kw.decode(), idx, ctx_str))
    else:
        print('  ❌ %s' % kw.decode())

# 列出所有 __TEXT sections 看有没有 __mod_init_func
print('\n=== sections ===')
ncmds = struct.unpack('<I', data[16:20])[0]
off = 32
for i in range(ncmds):
    cmd, cs = struct.unpack('<II', data[off:off+8])
    if cmd == 0x19:
        seg = data[off+8:off+24].split(b'\0')[0].decode('latin1','replace')
        nsects = struct.unpack('<I', data[off+64:off+68])[0]
        soff = off + 72
        for j in range(nsects):
            sn = data[soff:soff+16].split(b'\0')[0].decode('latin1','replace')
            seg2 = data[soff+16:soff+32].split(b'\0')[0].decode('latin1','replace')
            sz = struct.unpack('<Q', data[soff+48:soff+56])[0]
            addr = struct.unpack('<Q', data[soff+32:soff+40])[0]
            mark = ' ←' if 'init_func' in sn or 'interpose' in sn or 'thread' in sn or 'sub' in sn else ''
            if sz > 0:
                print('  %s.%s  addr=0x%08x sz=0x%x%s' % (seg2, sn, addr, sz, mark))
            soff += 80
    off += cs

# 搜 constructor 特征
print('\n=== constructor 相关 ===')
for s in [b'__attribute__((constructor', b'constructor', b'mod_init_func', b'MSInitialize',
          b'VCamLoad', b'VCamInit', b'VCamStart']:
    idx = data.find(s)
    if idx >= 0:
        print('  ✅ %s @ 0x%x' % (s.decode(), idx))
