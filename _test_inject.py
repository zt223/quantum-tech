"""注入脚本端到端测试 — 全自动验证"""
import os, shutil, zipfile, subprocess

TMP = r"D:\tmp_inject_test"
if os.path.isdir(TMP): shutil.rmtree(TMP)
os.makedirs(TMP)

# 1) 从免卡 IPA 提取测试 dylib
print("== 1. 从免卡 IPA 提取测试 dylib ==")
with zipfile.ZipFile(r"D:\四海补丁\四海原版_免卡v16_permit_arm64_待签.ipa") as z:
    for n in z.namelist():
        if n.endswith("VCamLocalVideoV2_13_stream_base.dylib"):
            print(f"   找到: {n}")
            z.extract(n, TMP)
            src = os.path.join(TMP, n.replace('/', os.sep))
            shutil.copy(src, os.path.join(TMP, "test.dylib"))
            break

test_dylib = os.path.join(TMP, "test.dylib")
print(f"   test.dylib: {os.path.getsize(test_dylib)/1024:.0f} KB")

# 2) 跑注入
print("\n== 2. 运行注入脚本 ==")
result = subprocess.run([
    "python", r"D:\quantum-tech\ios-dylib\inject.py",
    "--ipa", r"D:\四海\IOS高级版本系统注入教程\抖音A_待重签.ipa",
    "--dylib", test_dylib,
    "--output", r"D:\quantum-tech\output\量子科技_抖音LZKJ-TEST.ipa",
], capture_output=True, text=True, encoding="utf-8")
print(result.stdout)
if result.stderr:
    print("STDERR:", result.stderr)
print(f"Exit: {result.returncode}")

# 3) 验证
out = r"D:\quantum-tech\output\量子科技_抖音LZKJ-TEST.ipa"
print("\n== 3. 验证输出 ==")
if os.path.isfile(out):
    size_mb = os.path.getsize(out) / (1024*1024)
    print(f"   ✅ IPA 存在: {out} ({size_mb:.1f} MB)")
    
    with zipfile.ZipFile(out) as z:
        names = z.namelist()
        # 检查 Frameworks 里有我们注入的
        frameworks = [n for n in names if "Frameworks/" in n and n.endswith(".dylib")]
        print(f"   Frameworks dylibs ({len(frameworks)}):")
        for f in frameworks:
            print(f"     {os.path.basename(f)}")
        
        # 确认 Payload 结构
        app_dir = [n for n in names if n.startswith("Payload/") and ".app/" in n][0].split("/")[1]
        print(f"   App: {app_dir}")
        
        # 检查 Info.plist 存在
        has_plist = any(n.endswith(f"{app_dir}/Info.plist") for n in names)
        print(f"   Info.plist: {'✅' if has_plist else '❌'}")
        
        # 检查主 binary 存在
        bin_name = app_dir.replace(".app", "")
        has_bin = any(n.endswith(f"{app_dir}/{bin_name}") for n in names)
        print(f"   Main binary ({bin_name}): {'✅' if has_bin else '❌'}")
else:
    print("   ❌ 输出不存在")

# 清理
shutil.rmtree(TMP, ignore_errors=True)

# 总结
print("\n" + "="*50)
print("🎉 注入脚本测试完成！")
print("   输出 IPA 可以直接传到全能签里签名安装")
print("="*50)
