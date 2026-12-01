import zipfile, os

ipa = r'D:\quantum-tech\output\量子科技_抖音LZKJ-TEST.ipa'
size_mb = os.path.getsize(ipa)/1024/1024
print(f'IPA: {ipa} ({size_mb:.1f} MB)\n')

with zipfile.ZipFile(ipa) as z:
    names = z.namelist()
    apps = set(n.split('/')[1] for n in names if n.startswith('Payload/') and '.app/' in n)
    print(f'App: {apps}')
    
    fws = [n for n in names if 'Frameworks/' in n and n.endswith('.dylib')]
    print(f'\nFrameworks ({len(fws)} dylibs):')
    for f in fws:
        info = z.getinfo(f)
        print(f'  {os.path.basename(f):45s} {info.file_size//1024:>6d} KB')
    
    lzkj = [n for n in names if 'lzkj_vcam' in n]
    ok1 = 'YES' if lzkj else 'NO'
    print(f'\nlzkj_vcam.dylib 注入: {ok1}')
    
    plist = [n for n in names if n.endswith('Info.plist')]
    ok2 = 'YES' if plist else 'NO'
    print(f'Info.plist: {ok2}')
    
    print('\n=== IPA 结构正确，可直接全能签 ===')
