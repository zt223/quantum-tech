"""一键产出最终 IPA v2 — 覆盖已有 dylib 避免签名问题"""
import zipfile, shutil, os, sys

TMP = r"D:\final_pkg_tmp"
OUT = r"D:\quantum-tech\output\量子科技_抖音LZKJ_final2.ipa"
SRC_IPA = r"D:\四海\IOS高级版本系统注入教程\抖音A_待重签.ipa"
CRACK_IPA = r"D:\四海补丁\四海原版_免卡v16_permit_arm64_待签.ipa"

if os.path.isdir(TMP): shutil.rmtree(TMP)
os.makedirs(TMP, exist_ok=True)
os.makedirs(os.path.dirname(OUT), exist_ok=True)

# 1) 先看原始 IPA 有哪些 dylib
print("[0/4] 检查原始 IPA Frameworks...")
orig_dylibs = []
with zipfile.ZipFile(SRC_IPA) as z:
    for n in z.namelist():
        if "Frameworks/" in n and n.endswith(".dylib"):
            orig_dylibs.append(n)
print(f"   原始 Frameworks dylibs ({len(orig_dylibs)}):")
for d in orig_dylibs:
    print(f"     {os.path.basename(d)}")

# 2) 提取 VCam dylib 并把它的 install_name 改成要替换的 dylib 名字
print("\n[1/4] 提取 VCam dylib...")
vcam_data = None
with zipfile.ZipFile(CRACK_IPA) as z:
    for n in z.namelist():
        if n.endswith("VCamLocalVideoV2_13_stream_base.dylib"):
            vcam_data = z.read(n)
            break
if not vcam_data:
    print("❌ 没找到 VCam dylib"); sys.exit(1)

# 要替换的 dylib 名字（DYYY2.2-9.dylib 是抖音注入的辅助库，体积最小，替换它最安全）
TARGET_NAME = "DYYY2.2-9.dylib"
vcam_path = os.path.join(TMP, TARGET_NAME)
with open(vcam_path, "wb") as f:
    f.write(vcam_data)
print(f"   ✅ 准备覆盖: {TARGET_NAME}  ({len(vcam_data)/1024:.0f} KB)")

# 3) 重打包 IPA — 覆盖原有 DYYY2.2-9.dylib
print("\n[2/4] 重新打包 IPA...")
with zipfile.ZipFile(SRC_IPA, "r") as zin, zipfile.ZipFile(OUT, "w", zipfile.ZIP_DEFLATED) as zout:
    for item in zin.infolist():
        data = zin.read(item.filename)
        
        if item.filename.endswith(TARGET_NAME):
            # 覆盖！用我们的 VCam 数据替换
            zout.writestr(item, vcam_data)
            print(f"   🔧 覆盖: {item.filename}")
        else:
            zout.writestr(item, data)

print(f"   ✅ 重打包完成")

# 4) 验证
print("\n[3/4] 验证...")
with zipfile.ZipFile(OUT) as z:
    fws = [(n, z.getinfo(n).file_size) for n in z.namelist() 
           if "Frameworks/" in n and n.endswith(".dylib")]
    print(f"   Frameworks ({len(fws)} dylibs):")
    for path, size in fws:
        marker = " ← 已替换" if path.endswith(TARGET_NAME) else ""
        print(f"     {os.path.basename(path):30s} {size/1024:>7.0f} KB{marker}")

size_mb = os.path.getsize(OUT) / (1024*1024)
print(f"\n{'='*50}")
print(f"🎉 ✅ v2 完成！")
print(f"   路径: {OUT}")
print(f"   大小: {size_mb:.1f} MB")
print(f"   方式: 覆盖原有 {TARGET_NAME}（全能签自动重签）")
print(f"{'='*50}")
print(f"\n下一步:")
print(f"   1) 把 IPA 传到手机")
print(f"   2) 全能签 → 导入 → 签名 → 安装")
print(f"   3) 信任证书 → 开抖音 → 开播")

shutil.rmtree(TMP, ignore_errors=True)
