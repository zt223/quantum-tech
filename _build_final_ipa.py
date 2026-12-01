"""一键产出最终 IPA"""
import zipfile, shutil, os, sys

TMP = r"D:\final_pkg_tmp"
OUT = r"D:\quantum-tech\output\量子科技_抖音LZKJ_final.ipa"
SRC_IPA = r"D:\四海\IOS高级版本系统注入教程\抖音A_待重签.ipa"
CRACK_IPA = r"D:\四海补丁\四海原版_免卡v16_permit_arm64_待签.ipa"
INJECT_SCRIPT = r"D:\quantum-tech\ios-dylib\inject.py"

if os.path.isdir(TMP): shutil.rmtree(TMP)
os.makedirs(TMP, exist_ok=True)
os.makedirs(os.path.dirname(OUT), exist_ok=True)

# 1) 从免卡 IPA 提取 VCam dylib
print("[1/3] 从免卡 IPA 提取 VCam dylib...")
found_dylib = None
with zipfile.ZipFile(CRACK_IPA) as z:
    for n in z.namelist():
        if n.endswith("VCamLocalVideoV2_13_stream_base.dylib"):
            found_dylib = n
            z.extract(n, TMP)
            break
if not found_dylib:
    print("❌ 没找到 VCam dylib")
    sys.exit(1)

src = os.path.join(TMP, found_dylib.replace("/", os.sep))
dst = os.path.join(TMP, "lzkj_vcam.dylib")
shutil.copy(src, dst)
print(f"   ✅ lzkj_vcam.dylib = {os.path.getsize(dst)/1024:.0f} KB")

# 2) 调 inject.py
print("\n[2/3] 注入抖音 IPA...")
import subprocess
result = subprocess.run([
    sys.executable, INJECT_SCRIPT,
    "--ipa", SRC_IPA,
    "--dylib", dst,
    "--output", OUT,
], capture_output=True, text=True, encoding="utf-8")
print(result.stdout)
if result.stderr:
    print(result.stderr)
if result.returncode != 0:
    print("❌ 注入失败")
    sys.exit(1)

# 3) 验证
print("\n[3/3] 验证最终 IPA...")
with zipfile.ZipFile(OUT) as z:
    fws = [os.path.basename(n) for n in z.namelist() if "Frameworks/" in n and n.endswith(".dylib")]
    apps = set(n.split("/")[1] for n in z.namelist() if n.startswith("Payload/") and ".app/" in n)
    print(f"   App: {apps}")
    print(f"   Frameworks ({len(fws)}):")
    for f in fws: print(f"     - {f}")
    has_lzkj = any("lzkj" in f or "VCamLocalVideo" in f for f in fws)
    print(f"   lzkj_vcam 注入: {'✅' if has_lzkj else '❌'}")

size_mb = os.path.getsize(OUT) / (1024*1024)
print(f"\n{'='*50}")
print(f"🎉 最终 IPA 产出完成！")
print(f"   路径: {OUT}")
print(f"   大小: {size_mb:.1f} MB")
print(f"{'='*50}")
print(f"\n下一步:")
print(f"   1) 把 IPA 传到手机（微信/隔空投送/文件传输）")
print(f"   2) 打开 全能签 → 文件 → 导入 IPA")
print(f"   3) 选中 IPA → 签名 → 选证书 → 安装")
print(f"   4) 信任开发者证书 → 打开抖音 → 开播")
print(f"   5) 电脑开量子科技 → USB VCam → 推流")

# 清理
shutil.rmtree(TMP, ignore_errors=True)
