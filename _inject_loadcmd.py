"""LC_LOAD_DYLIB 注入：把主 binary 里不用的 libswift_Concurrency 引用替换成我们的 dylib
让 dyld 自动加载自研 dylib，绕开 loadcontrol 的 dlopen 机制。"""
import zipfile, struct, os

IPA = r'D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa'
DYLIB_PATH = '@rpath/VCamLocalVideoV2_13_stream_base.dylib'
TARGET_OLD = '/usr/lib/swift/libswift_Concurrency.dylib'
SELF_DYLIB = r'D:\quantum-tech\ios-dylib\artifacts\VCamLocalVideoV2_13_stream_base.dylib'
OUT_IPA = r'D:\quantum-tech\output\量子科技_抖音_LZKJ自研v18.ipa'


def find_lc(d, cmd_target):
    """返回所有匹配 cmd 的 (offset, cmdsize) 列表"""
    ncmds = struct.unpack('<I', d[16:20])[0]
    off = 32
    out = []
    for i in range(ncmds):
        cmd, cmdsize = struct.unpack('<II', d[off:off+8])
        if cmd == cmd_target:
            out.append((off, cmdsize))
        off += cmdsize
    return out


def main():
    with zipfile.ZipFile(IPA) as z:
        main_bin = bytearray(z.read('Payload/Aweme.app/Aweme'))
        print(f'主 binary: {len(main_bin)} 字节')

    # 1) 查 LC_RPATH (0x8000001C)
    rpaths = []
    for off, cmdsize in find_lc(main_bin, 0x8000001C):
        path = main_bin[off+8:off+cmdsize].split(b'\0')[0].decode('latin1', 'replace')
        rpaths.append(path)
    print('LC_RPATH:', rpaths)

    # 2) 找 libswift_Concurrency 的 LC_LOAD_DYLIB
    target_off = None
    target_cmdsize = None
    target_name_off = None
    for off, cmdsize in find_lc(main_bin, 0xC):
        no = struct.unpack('<I', main_bin[off+8:off+12])[0]
        name = main_bin[off+no:off+cmdsize].split(b'\0')[0].decode('latin1', 'replace')
        if name == TARGET_OLD:
            target_off = off
            target_cmdsize = cmdsize
            target_name_off = no
            print(f'找到 {TARGET_OLD}: off=0x{off:x} cmdsize={cmdsize} name_off={no}')

    if target_off is None:
        print('❌ 未找到目标 LC_LOAD_DYLIB')
        return

    # 3) 替换 name 字符串
    new_name = DYLIB_PATH.encode('ascii') + b'\0'
    name_space = target_cmdsize - target_name_off
    print(f'新路径 "{DYLIB_PATH}" = {len(new_name)} 字节, name 空间 {name_space} 字节')
    assert len(new_name) <= name_space, f'空间不够: {len(new_name)} > {name_space}'

    # 清空 name 区域（填 0），再写新 name
    start = target_off + target_name_off
    end = target_off + target_cmdsize
    main_bin[start:end] = b'\0' * (end - start)
    main_bin[start:start+len(new_name)] = new_name
    print(f'✅ 已替换为 {DYLIB_PATH}')

    # 4) 验证
    no = struct.unpack('<I', main_bin[target_off+8:target_off+12])[0]
    check = main_bin[target_off+no:target_off+target_cmdsize].split(b'\0')[0].decode('ascii')
    print(f'验证读取: "{check}"')
    assert check == DYLIB_PATH, '验证失败'

    # 5) 打包 v6 IPA：替换主 binary + 替换自研 dylib
    self_dylib = open(SELF_DYLIB, 'rb').read()
    print(f'自研 dylib: {len(self_dylib)} 字节')

    with zipfile.ZipFile(IPA) as zin, zipfile.ZipFile(OUT_IPA, 'w', zipfile.ZIP_DEFLATED) as zout:
        for item in zin.infolist():
            data = zin.read(item.filename)
            if item.filename == 'Payload/Aweme.app/Aweme':
                zout.writestr(item, bytes(main_bin))
            elif item.filename == 'Payload/Aweme.app/Frameworks/VCamLocalVideoV2_13_stream_base.dylib':
                zout.writestr(item, self_dylib)
            else:
                zout.writestr(item, data)
    print(f'✅ 产出: {OUT_IPA} ({os.path.getsize(OUT_IPA)/1024/1024:.1f} MB)')


if __name__ == '__main__':
    main()
