"""逆向原版 VCam dylib 核心类结构：找 VCamForwardedOutputState ObjC 类的 ivar 布局"""
import struct, os

data = open(r'D:\四海\vcam3.8.26.dylib.extracted','rb').read()
print('size: %d KB' % (len(data)/1024))

# ObjC class list 在 __DATA_CONST.__objc_classlist
# 先找 __objc_classlist 的虚拟地址
# 方法：找 LC_SEGMENT_64 遍历找 objc_classlist 所在 section
ncmds = struct.unpack('<I', data[16:20])[0]
off = 32
sections = []  # (segname, sectname, addr, size, offset)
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
    """virtual memory address -> file offset"""
    for seg, sec, addr, sz, foff in sections:
        if addr <= vmaddr < addr + sz:
            return vmaddr - addr + foff
    return None

# 找 objc_classlist
print('\n=== 找 VCamForwardedOutputState ObjC 类 ===')
for seg, sec, addr, sz, foff in sections:
    if 'objc_classlist' in sec or 'nlclslist' in sec:
        file_off = foff
        # 每个 classref 是 8 字节指针，指到 __objc_class 结构
        print('section %s.%s vm=0x%x file=0x%x sz=0x%x' % (seg, sec, addr, foff, sz))
        n = sz // 8
        for i in range(min(n, 5000)):
            cl_addr = struct.unpack('<Q', data[file_off+i*8:file_off+i*8+8])[0]
            if cl_addr == 0: continue
            cl_off = vm2off(cl_addr)
            if cl_off is None: continue
            # objc_class 前 32 字节: isa, superclass, cache_vtable, data_ptr (off 32)
            data_off = struct.unpack('<Q', data[cl_off+32:cl_off+40])[0]
            if data_off == 0: continue
            data_file_off = vm2off(data_off & 0x0000000ffffffff)
            if data_file_off is None: continue
            # class_ro_t: flags(4), instanceStart(4), instanceSize(4), reserved(4), ivarLayout(ptr), name(ptr)
            flags = struct.unpack('<I', data[data_file_off:data_file_off+4])[0]
            instanceStart = struct.unpack('<I', data[data_file_off+4:data_file_off+8])[0]
            instanceSize = struct.unpack('<I', data[data_file_off+8:data_file_off+12])[0]
            name_ptr = struct.unpack('<Q', data[data_file_off+16:data_file_off+24])[0]
            name_off = vm2off(name_ptr & 0x0000000ffffffff)
            if name_off is None: continue
            name = data[name_off:name_off+64].split(b'\0')[0].decode('latin1','replace')
            if any(k in name for k in ['VCamReplacement','VCamForwarded','VCamHost','VCamIntegrity','VCamLoad', 'VCamLocal', 'VCamSession']):
                print('\nClass: %s' % name)
                print('  instanceSize=%d instanceStart=%d flags=0x%x' % (instanceSize, instanceStart, flags))
                # 读 ivars list
                base_ivar_ptr = data_file_off + 40  # class_ro_t ivars 偏移
                ivars_ptr = struct.unpack('<Q', data[base_ivar_ptr:base_ivar_ptr+8])[0]
                if ivars_ptr:
                    ivars_off = vm2off(ivars_ptr & 0x0000000ffffffff)
                    if ivars_off:
                        count = struct.unpack('<I', data[ivars_off+4:ivars_off+8])[0]
                        print('  ivar count: %d' % count)
                        for j in range(count):
                            ivar_off = ivars_off + 8 + j*24  # ivar_t: offset(4), name_ptr(8), type_ptr(8), alignment(4), size(4)... wait let me check
                            # arm64 ivar_t is: uint32_t offset; char *name; char *type; uint32_t alignment; uint32_t size; => 4+8+8+4+4=28, but packed? Let me try
                            off32 = struct.unpack('<I', data[ivar_off:ivar_off+4])[0]
                            name_p = struct.unpack('<Q', data[ivar_off+4:ivar_off+12])[0]
                            type_p = struct.unpack('<Q', data[ivar_off+12:ivar_off+20])[0]
                            align = struct.unpack('<I', data[ivar_off+20:ivar_off+24])[0]
                            size = struct.unpack('<I', data[ivar_off+24:ivar_off+28])[0]
                            name_file = vm2off(name_p & 0x0000000ffffffff)
                            if name_file:
                                ivname = data[name_file:name_file+64].split(b'\0')[0].decode('latin1','replace')
                            else:
                                ivname = '(unknown)'
                            print('    +%02x [%d] %s  type_ptr=0x%x' % (off32, size, ivname, type_p))
