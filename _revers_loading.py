"""验原版 IPA 怎么加载 VCam：Info.plist / Entitlements / embedded.mobileprovision / main binary env vars"""
import zipfile, struct

IPA = r'D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa'

with zipfile.ZipFile(IPA,'r') as z:
    names = z.namelist()
    print('=== 原版 IPA 关键文件 ===')
    for n in names:
        bn = n.split('/')[-1]
        if any(k in bn.lower() for k in ['plist','entitle','provision','swift','launch','env','control','info','resource']):
            print('  ' + n)

    # 读 Info.plist
    print('\n=== Info.plist ===')
    if 'Payload/Aweme.app/Info.plist' in names:
        data = z.read('Payload/Aweme.app/Info.plist')
        # 直接搜关键字符串
        for s in [b'DYLD_INSERT_LIBRARIES', b'Frameworks', b'LoadControl', b'VCam',
                  b'UIApplicationExitsOnSuspend', b'Electron', b'ExeName']:
            if s in data:
                print('  ✅ ' + s.decode())
            else:
                print('  ❌ ' + s.decode())
        # 完整读（如果是 xml/plist）
        try:
            import plistlib
            p = plistlib.loads(data)
            print('\n  CFBundleExecutable:', p.get('CFBundleExecutable'))
            print('  CFBundleIdentifier:', p.get('CFBundleIdentifier'))
            print('  全部 keys:', list(p.keys()))
        except Exception as e:
            print('  plistlib load fail: ' + str(e))

    # 读 embedded.mobileprovision 里的 Entitlements
    print('\n=== embedded.mobileprovision (Entitlements) ===')
    for n in names:
        if 'embedded.mobileprovision' in n:
            data = z.read(n)
            # 解 CMS 签名部分
            try:
                import plistlib
                # mobileprovision 里 entitlements 是 plist
                start = data.find(b'<?xml')
                if start < 0: start = data.find(b'<!DOCTYPE')
                if start >= 0:
                    p = plistlib.loads(data[start:])
                    ent = p.get('Entitlements', {})
                    print('  Entitlements:')
                    for k,v in ent.items():
                        print('    %s = %s' % (k, str(v)[:120]))
                else:
                    print('  no plist in mobileprovision')
            except Exception as e:
                print('  mobileprovision parse fail: ' + str(e))

    # 读 main binary 搜 DYLD_INSERT
    print('\n=== main binary DYLD_INSERT ===')
    main = z.read('Payload/Aweme.app/Aweme')
    for s in [b'DYLD_INSERT_LIBRARIES', b'insert_dylib', b'DYLD_', b'Frameworks/LoadControl',
              b'Frameworks/VCam', b'Frameworks/lzkj']:
        idx = main.find(s)
        if idx >= 0:
            ctx = main[max(0,idx-20):idx+len(s)+50]
            print('  ✅ %s @ 0x%x: %s' % (s.decode(), idx, ''.join(chr(b) if 32<=b<127 else '.' for b in ctx)))
        else:
            print('  ❌ %s' % s.decode())
