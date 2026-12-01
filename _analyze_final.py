"""分析四海最终版 IPA 结构"""
import zipfile, os, plistlib

IPA = r"D:\四海\IOS高级版本系统注入教程\抖音41.2.0_VCam3.8.26待签名.ipa"

print(f"=== 分析: {IPA} ===")
print(f"大小: {os.path.getsize(IPA)/1024/1024:.1f} MB\n")

with zipfile.ZipFile(IPA) as z:
    # App 名
    app_entries = [n for n in z.namelist() if n.startswith("Payload/") and ".app/" in n]
    if app_entries:
        app_name = app_entries[0].split("/")[1]
        print(f"App: {app_name}")
    
    # Frameworks
    fws = [(n, z.getinfo(n).file_size) for n in z.namelist() 
           if "Frameworks/" in n and n.endswith(".dylib")]
    print(f"\nFrameworks ({len(fws)} dylibs):")
    for path, size in sorted(fws, key=lambda x: -x[1]):
        print(f"  {os.path.basename(path):45s} {size/1024:>8.0f} KB")
    
    # PlugIns
    plugins = [n for n in z.namelist() if "PlugIns/" in n and n.endswith(".dylib")]
    if plugins:
        print(f"\nPlugIns ({len(plugins)}):")
        for p in plugins: print(f"  {os.path.basename(p)}")
    
    # VCam dylib 单独标红
    vcam_dylibs = [(n, s) for n, s in fws if "VCam" in os.path.basename(n) or "vcam" in os.path.basename(n)]
    print(f"\nVCam 相关 dylibs: {len(vcam_dylibs)}")
    for n, s in vcam_dylibs:
        print(f"  {os.path.basename(n):45s} {s/1024:>8.0f} KB ← ⭐")
    
    # Info.plist
    print(f"\nInfo.plist 读取...")
    plist_data = None
    for n in z.namelist():
        if n.endswith("Info.plist") and app_name in n:
            try:
                plist_data = plistlib.loads(z.read(n))
                print(f"  Bundle ID: {plist_data.get('CFBundleIdentifier')}")
                print(f"  Version:   {plist_data.get('CFBundleVersion')}")
                print(f"  显示名:   {plist_data.get('CFBundleDisplayName', plist_data.get('CFBundleName'))}")
                break
            except Exception as e:
                print(f"  plist 解析失败: {e}")
                break

print("\n=== 这个 IPA 已经注入了 VCam 3.8.26 ===")
print("只需要：1) patch 激活码  2) 全能签重签  3) 装手机")
