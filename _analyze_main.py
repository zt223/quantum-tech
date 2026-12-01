"""分析抖音主 binary (Aweme 壳) 的 Mach-O 结构，确定 LC_LOAD_DYLIB 注入策略"""
import zipfile, struct

IPA = r'D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa'


def parse_thin(s, label):
    magic = struct.unpack('<I', s[:4])[0]
    cputype = struct.unpack('<i', s[4:8])[0]
    ncmds = struct.unpack('<I', s[16:20])[0]
    sizeofcmds = struct.unpack('<I', s[20:24])[0]
    flags = struct.unpack('<I', s[24:28])[0]
    print(f'{label}: magic=0x{magic:08X} cputype={cputype} ncmds={ncmds} sizeofcmds={sizeofcmds} flags=0x{flags:08X}')
    off = 32
    seg_text_fileoff = None
    seg_text_filesize = None
    last_lc_end = 32
    for i in range(ncmds):
        cmd, cmdsize = struct.unpack('<II', s[off:off+8])
        if cmd == 0x19:  # SEGMENT_64
            segname = s[off+8:off+24].split(b'\0')[0].decode()
            vmaddr, vmsize, fileoff, filesize = struct.unpack('<QQQQ', s[off+24:off+56])
            if segname == '__TEXT':
                seg_text_fileoff = fileoff
                seg_text_filesize = filesize
                print(f'  __TEXT: fileoff=0x{fileoff:x} filesize=0x{filesize:x}')
        elif cmd == 0xC or cmd == 0x8000001F:
            no = struct.unpack('<I', s[off+8:off+12])[0]
            name = s[off+no:off+cmdsize].split(b'\0')[0].decode('latin1', 'replace')
            print(f'  LC_LOAD_DYLIB ({cmd & 0x7fffffff:#x}): "{name}" cmdsize={cmdsize}')
        last_lc_end = off + cmdsize
        off += cmdsize
    # load command 区域结束位置 vs __TEXT 段开始位置（间隙 = 可用空间）
    print(f'  load commands 结束于 file offset 0x{last_lc_end:x}')
    if seg_text_fileoff is not None:
        gap = seg_text_fileoff - last_lc_end
        print(f'  __TEXT 段开始于 0x{seg_text_fileoff:x}')
        print(f'  >>> 可用间隙: {gap} 字节 ({gap} > 添加一条 LC_LOAD_DYLIB 所需 {8 + 8 + len("xxx") + 1})')


with zipfile.ZipFile(IPA) as z:
    d = z.read('Payload/Aweme.app/Aweme')
    print(f'主 binary 大小: {len(d)} 字节')
    magic = struct.unpack('>I', d[:4])[0]
    if magic == 0xCAFEBABE:
        n = struct.unpack('>I', d[4:8])[0]
        print(f'FAT binary, {n} slices')
        for i in range(n):
            ct, cs, off, sz, al = struct.unpack('>iiIII', d[8+i*20:8+i*20+20])
            print(f'  slice {i}: cputype=0x{ct:08X} sub=0x{cs & 0xFFFFFFFF:X} offset={off} size={sz}')
            parse_thin(d[off:off+sz], f'    [slice {i}]')
    else:
        parse_thin(d, 'thin')
