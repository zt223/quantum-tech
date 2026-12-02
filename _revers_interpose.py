"""搜原版 interpose 段 + 关键 dyld hook 结构"""
import struct

data = open(r'D:\四海\vcam3.8.26.dylib.extracted','rb').read()
print('size: %d KB' % (len(data)/1024))

# 找 __interpose 的地址和内容
# dyld interpose 结构: struct interpose_s { void *new_func; void *orig_func; const char *name; };
# 每个 24 字节 (8+8+8)
# 搜索：凡是 24 字节对齐，里面有两个指针 + 一个字符串指针

ncmds = struct.unpack('<I', data[16:20])[0]
off = 32
sections = []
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
            file_off = struct.unpack('<I', data[soff+40:soff+44])[0]
            sections.append((seg2, sn, addr, sz, file_off))
            soff += 80
    off += cs

def vm2off(vmaddr):
    for seg, sec, addr, sz, foff in sections:
        if addr <= vmaddr < addr + sz:
            return vmaddr - addr + foff
    return None

# interpose section
for seg, sec, addr, sz, foff in sections:
    if 'interpose' in sec:
        print('\n=== %s.%s vm=0x%x file=0x%x sz=%d ===' % (seg, sec, addr, foff, sz))
        # 每个 entry 24 bytes: new_func(8), orig_func(8), name_ptr(8)
        n_entries = sz // 24
        file_start = foff
        for i in range(n_entries):
            en_off = file_start + i*24
            new_f, orig_f, name_p = struct.unpack('<QQQ', data[en_off:en_off+24])
            name_off = vm2off(name_p & 0x0000000ffffffff) if name_p else None
            name = ''
            if name_off and name_off < len(data):
                name = data[name_off:name_off+128].split(b'\0')[0].decode('latin1','replace')
            print('  [%2d] name=%s  new=0x%x orig=0x%x' % (i, name, new_f, orig_f))

# 搜 dlsym / dlopen / objc_msgSend / method_setImplementation / class_replaceMethod
print('\n=== 原版用什么 hook 方法？===')
hook_methods = [b'method_setImplementation', b'class_replaceMethod', b'method_exchangeImplementations',
                b'MSHookMessageEx', b'objc_setAssociatedObject', b'objc_getAssociatedObject',
                b'class_addMethod', b'objc_msgSend', b'dlopen', b'dlsym', b'interpose',
                b'fishhook', b'ev_(cstr)_symbol', b'rebinding_bindings',
                b'__DATA,__interpose', b'_interpose']
for h in hook_methods:
    idx = data.find(h)
    if idx >= 0:
        print('  ✅ ' + h.decode() + ' @ 0x%x' % idx)

# LoadMarker 导出符号
print('\n=== VCam 导出符号 ===')
markers = [b'VCamLocalVideoV2LoadMarker', b'VCamLocalVideoV2ABIVersion', b'VCamLocalVideoV2BuildInfo']
for m in markers:
    idx = data.find(m)
    if idx >= 0:
        # 找附近的字符串引用，前面可能有 __cstring 或符号表引用
        ctx = data[max(0,idx-32):idx+256]
        # 尝试找前面 4 字节 0（selector 终止），前面还有 ObjC class name
        print('  %s' % m.decode())

# 搜 VCamLocalVideoV2 周围的 ObjC method names
print('\n=== VCamLocalVideoV2LoadMarker 周围 ===')
idx = data.find(b'VCamLocalVideoV2LoadMarker')
ctx = data[max(0,idx-200):idx+200]
print('  '.join(chr(b) if 32<=b<127 else '\n' for b in ctx))
