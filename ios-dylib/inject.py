#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
量子科技 iOS VCam —— 一键注入脚本 (Python 版)

和 build_ipa.ps1 功能完全一样，选你顺手的用。

用法：
  python inject.py                           # 默认路径
  python inject.py --ipa "xxx.ipa" --dylib "liblzkj_vcam.dylib"
  python inject.py --ipa "xxx.ipa" --dylib "liblzkj_vcam.dylib" --output "out.ipa"
"""
import argparse
import os
import shutil
import struct
import sys
import zipfile
from pathlib import Path


def is_macho(path: str) -> bool:
    """判断文件是不是 Mach-O (iOS 可执行/动态库)"""
    try:
        with open(path, 'rb') as f:
            magic = f.read(4)
        magic_int = struct.unpack('>I', magic)[0] if len(magic) == 4 else 0
        return magic_int in (
            0xFEEDFACE, 0xFEEDFACF, 0xFEEDF00D,  # Mach-O
            0xCAFEBABE, 0xBEBAFECA,                 # fat/universal
        )
    except Exception:
        return False


def set_perms(path: str):
    """给 Mach-O 文件加可执行权限"""
    if is_macho(path):
        os.chmod(path, 0o755)
    else:
        os.chmod(path, 0o644)


def inject(ipa_in: str, dylib_in: str, ipa_out: str):
    print()
    print("=" * 50)
    print("  量子科技 iOS VCam —— Python 注入器")
    print("=" * 50)
    print()

    # ---- 1. 验证输入 ----
    if not os.path.isfile(ipa_in):
        print(f"❌ IPA 不存在: {ipa_in}")
        return 1
    if not os.path.isfile(dylib_in):
        print(f"❌ dylib 不存在: {dylib_in}")
        return 1

    ipa_size_mb = os.path.getsize(ipa_in) / (1024 * 1024)
    dylib_size_kb = os.path.getsize(dylib_in) / 1024
    print(f"📥 IPA:    {ipa_in} ({ipa_size_mb:.1f} MB)")
    print(f"🔩 dylib:  {dylib_in} ({dylib_size_kb:.0f} KB)")

    # ---- 2. 解压 ----
    work_dir = os.path.join(os.path.dirname(ipa_out), "_work")
    if os.path.isdir(work_dir):
        shutil.rmtree(work_dir)
    os.makedirs(work_dir, exist_ok=True)

    print("\n📦 解压 IPA...")
    with zipfile.ZipFile(ipa_in, 'r') as zf:
        zf.extractall(work_dir)

    payload = os.path.join(work_dir, "Payload")
    apps = [d for d in os.listdir(payload) if d.endswith('.app')]
    if not apps:
        print("❌ IPA 里没找到 .app")
        return 1
    app_path = os.path.join(payload, apps[0])
    print(f"   ✅ {apps[0]}")

    # ---- 3. 检查 Frameworks ----
    frameworks = os.path.join(app_path, "Frameworks")
    if not os.path.isdir(frameworks):
        os.makedirs(frameworks)

    has_substrate = os.path.isfile(os.path.join(frameworks, "libsubstrate.dylib")) or \
                    any(os.path.isfile(os.path.join(root, "libsubstrate.dylib"))
                        for root, _, _ in os.walk(app_path))

    # ---- 4. 注入 ----
    dest = os.path.join(frameworks, "lzkj_vcam.dylib")
    shutil.copy2(dylib_in, dest)
    print(f"🔧 注入: lzkj_vcam.dylib → Frameworks/")

    if has_substrate:
        print("   ✅ libsubstrate.dylib 存在 → substrate hook 可用")
    else:
        print("   ⚠️  无 libsubstrate → 只靠 constructor 执行（视频链路 OK，hook 受限）")

    # ---- 5. 修权限 ----
    print("🔨 修复权限...")
    for root, dirs, files in os.walk(app_path):
        os.chmod(root, 0o755)
        for f in files:
            set_perms(os.path.join(root, f))

    # ---- 6. 打包 ----
    print(f"📦 重新打包 → {ipa_out}")
    os.makedirs(os.path.dirname(ipa_out), exist_ok=True)
    with zipfile.ZipFile(ipa_out, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for root, dirs, files in os.walk(payload):
            for fname in files:
                full = os.path.join(root, fname)
                arcname = os.path.relpath(full, work_dir).replace('\\', '/')
                zf.write(full, arcname)

    final_mb = os.path.getsize(ipa_out) / (1024 * 1024)

    # ---- 7. 清理 ----
    shutil.rmtree(work_dir, ignore_errors=True)

    print()
    print("=" * 50)
    print(f"  ✅ 完成！{ipa_out} ({final_mb:.1f} MB)")
    print("=" * 50)
    print()
    print("📱 iPhone 端：")
    print("   1) IPA 传到手机（微信/AirDrop/文件 App）")
    print("   2) 全能签 → 导入 IPA → 签名 → 安装")
    print("   3) 打开抖音（注入版）→ 进入直播预览")
    print("   4) PC 端量子科技 → USB VCam → 推流")
    print()
    return 0


def main():
    parser = argparse.ArgumentParser(description="量子科技 iOS VCam 注入器")
    repo_root = Path(__file__).resolve().parent.parent
    parser.add_argument("--ipa",   default=r"D:\四海\IOS高级版本系统注入教程\抖音A_待重签.ipa")
    parser.add_argument("--dylib", default=str(repo_root / "ios-dylib" / "build" / "liblzkj_vcam.dylib"))
    parser.add_argument("--output", default=str(repo_root / "output" / "量子科技_抖音LZKJ.ipa"))
    args = parser.parse_args()
    return inject(args.ipa, args.dylib, args.output)


if __name__ == "__main__":
    sys.exit(main())
