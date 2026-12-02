import zipfile, struct

IPA_ORIG = r'D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa'
IPA_V19 = r'D:\quantum-tech\output\量子科技_抖音_LZKJ自研v19.ipa'

def load_cmds(bin_data):
    """返回所有 load commands: [(cmd, cmdsize, dict of fields)]"""
    ncmds = struct.unpack('<I', bin_data[16:20])[0]
    off = 32
    out = []
    for i in range(ncmds):
        cmd, cmdsize = struct.unpack('<II', bin_data[off:off+8])
        entry = {'idx': i, 'off': off, 'cmd': cmd, 'cmdsize': cmdsize}
        if cmd == 0xC:  # LC_LOAD_DYLIB
            no = struct.unpack('<I', bin_data[off+8:off+12])[0]
            name = bin_data[off+no:off+cmdsize].split(b'\0')[0].decode('ascii', 'replace')
            entry['name'] = name
        elif cmd == 0x8000001C:  # LC_RPATH
            no = struct.unpack('<I', bin_data[off+8:off+12])[0]
            path = bin_data[off+no:off+cmdsize].split(b'\0')[0].decode('ascii', 'replace')
            entry['path'] = path
        elif cmd == 0xD:  # LC_ID_DYLIB
            no = struct.unpack('<I', bin_data[off+8:off+12])[0]
            name = bin_data[off+no:off+cmdsize].split(b'\0')[0].decode('ascii', 'replace')
            entry['name'] = name
        out.append(entry)
        off += cmdsize
    return out

def check_ipa(label, ipa_path):
    print(f'\n{"="*60}')
    print(f'IPA: {label}')
    print(f'{"="*60}')
    with zipfile.ZipFile(ipa_path) as z:
        main_bin = z.read('Payload/Aweme.app/Aweme')
        cmds = load_cmds(main_bin)
        
        print(f'\n主 binary LC_RPATH:')
        for c in cmds:
            if c['cmd'] == 0x8000001C:
                print(f'  [{c["idx"]}] "{c["path"]}"')
        
        print(f'\n主 binary LC_LOAD_DYLIB (全部):')
        for c in cmds:
            if c['cmd'] == 0xC:
                marker = '  ← 我们的' if 'VCamLocal' in c['name'] else ''
                print(f'  [{c["idx"]}] "{c["name"]}"{marker}')
        
        # 原版四海也注入了 VCam dylib → 看看它的路径
        vcam_dylibs = [n for n in z.namelist() if 'VCam' in n or 'vcam' in n.lower()]
        print(f'\nIPA 里的 VCam dylib 文件:')
        for v in vcam_dylibs:
            info = z.getinfo(v)
            print(f'  {v} ({info.file_size/1024:.1f} KB)')

check_ipa('原版四海 (未注入我们的)', IPA_ORIG)
check_ipa('我们的 v19 注入版', IPA_V19)
