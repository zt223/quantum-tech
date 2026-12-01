# ========================================================================
#  量子科技 iOS VCam —— 一键注入 + 全能签准备脚本
#  (Windows PowerShell 5+)
#
#  用法：右键 "使用 PowerShell 运行"，或在 PowerShell 里执行：
#    powershell -ExecutionPolicy Bypass -File build_ipa.ps1
#
#  输出：D:\quantum-tech\output\量子科技_抖音LZKJ.ipa
#  然后把这个 IPA 传到 iPhone → 全能签 → 签名 → 安装
# ========================================================================

param(
    [string]$IpaPath   = "D:\四海\IOS高级版本系统注入教程\抖音A_待重签.ipa",
    [string]$DylibPath = "",   # 留空则自动找 ios-dylib\build\liblzkj_vcam.dylib
    [string]$OutputDir = "D:\quantum-tech\output",
    [string]$WorkDir   = ""    # 留空则用临时目录
)

$ErrorActionPreference = "Stop"

# ---------- 路径 ----------
$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrEmpty($DylibPath)) {
    $DylibPath = Join-Path $RepoRoot "ios-dylib\build\liblzkj_vcam.dylib"
}
if ([string]::IsNullOrEmpty($WorkDir)) {
    $WorkDir = Join-Path $OutputDir "_work"
}
$FinalIpa  = Join-Path $OutputDir "量子科技_抖音LZKJ.ipa"

Write-Host ""
Write-Host "============================================" -ForegroundColor Cyan
Write-Host "  量子科技 iOS VCam —— 一键注入脚本" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan
Write-Host ""

# ---------- 1. 检查输入 ----------
Write-Host "[1/5] 检查输入文件..." -ForegroundColor Yellow

if (-not (Test-Path $IpaPath)) {
    Write-Host "  ❌ IPA 不存在: $IpaPath" -ForegroundColor Red
    Write-Host "     请用 -IpaPath 指定正确路径"
    exit 1
}
$ipaSize = [math]::Round((Get-Item $IpaPath).Length / 1MB, 1)
Write-Host "  ✅ IPA: $IpaPath ($ipaSize MB)" -ForegroundColor Green

if (-not (Test-Path $DylibPath)) {
    Write-Host ""
    Write-Host "  ❌ 自研 dylib 不存在: $DylibPath" -ForegroundColor Red
    Write-Host ""
    Write-Host "  📥 请先去 GitHub Actions 编译下载："
    Write-Host "     1. 推代码到 GitHub"
    Write-Host "     2. Actions → Build iOS VCam Dylib → Run workflow"
    Write-Host "     3. Artifacts → 下载 liblzkj_vcam.dylib"
    Write-Host "     4. 放到: $DylibPath"
    exit 1
}
$dylibSize = [math]::Round((Get-Item $DylibPath).Length / 1KB, 0)
Write-Host "  ✅ dylib: $DylibPath ($dylibSize KB)" -ForegroundColor Green

# ---------- 2. 清理 & 准备 ----------
Write-Host ""
Write-Host "[2/5] 准备工作目录..." -ForegroundColor Yellow

if (Test-Path $WorkDir) { Remove-Item $WorkDir -Recurse -Force }
New-Item -ItemType Directory -Path $WorkDir | Out-Null
New-Item -ItemType Directory -Path $OutputDir | Out-Null
Write-Host "  ✅ 工作目录: $WorkDir" -ForegroundColor Green

# ---------- 3. 解压 IPA ----------
Write-Host ""
Write-Host "[3/5] 解压 IPA..." -ForegroundColor Yellow

$zipPath = Join-Path $WorkDir "source.zip"
Copy-Item $IpaPath $zipPath
Expand-Archive -Path $zipPath -DestinationPath $WorkDir -Force
Remove-Item $zipPath -Force

$payloadDir = Join-Path $WorkDir "Payload"
$appDir = Get-ChildItem $payloadDir -Directory | Select-Object -First 1
Write-Host "  ✅ App: $($appDir.Name)" -ForegroundColor Green

# 显示 Frameworks 里有什么
Write-Host "  Frameworks 目录内容:"
Get-ChildItem $appDir.FullName -Filter "*.dylib" -Recurse | ForEach-Object {
    Write-Host "    $($_.Name)  ($([math]::Round($_.Length/1KB,0)) KB)"
}

# ---------- 4. 注入 dylib ----------
Write-Host ""
Write-Host "[4/5] 注入自研 dylib..." -ForegroundColor Yellow

# 策略：放到 Frameworks/ 下，命名 lzkj_vcam.dylib
# 免卡 IPA 里有 libsubstrate.dylib，substrate 会自动加载它
# 原版抖音A 里没有 substrate，我们的 dylib 靠 __attribute__((constructor)) 自己跑
$frameworksDir = Join-Path $appDir.FullName "Frameworks"
if (-not (Test-Path $frameworksDir)) {
    New-Item -ItemType Directory -Path $frameworksDir | Out-Null
}

$destDylib = Join-Path $frameworksDir "lzkj_vcam.dylib"
Copy-Item $DylibPath $destDylib

# 修复权限（Windows 上没 chmod，全能签自己会处理）
Write-Host "  ✅ lzkj_vcam.dylib → Frameworks/" -ForegroundColor Green

# 检查 libsubstrate 是否存在
$substrate = Get-ChildItem $appDir.FullName -Filter "libsubstrate.dylib" -Recurse -ErrorAction SilentlyContinue
if ($substrate) {
    Write-Host "  ✅ libsubstrate.dylib 已存在 → substrate hook 可用" -ForegroundColor Green
} else {
    Write-Host "  ⚠️  原版 IPA 没有 libsubstrate.dylib" -ForegroundColor Yellow
    Write-Host "     → lzkj_vcam 的 constructor 会执行（监听 38471 + 解码 H.264）"
    Write-Host "     → 但 substrate hook 功能不可用"
}

# 可选：创建一个 .dylib 的 LoadCommand 让 dyld 自动加载
# 全能签重签时会自动处理 Entitlements 和 LoadCommands

# ---------- 5. 重新打包 ----------
Write-Host ""
Write-Host "[5/5] 重新打包 IPA..." -ForegroundColor Yellow

if (Test-Path $FinalIpa) { Remove-Item $FinalIpa -Force }

# PowerShell 的 Compress-Archive 会把整个目录打进去，需要正确的结构
# IPA 要求：Payload/xxx.app/... 在 zip 根
Push-Location $WorkDir
Compress-Archive -Path "Payload" -DestinationPath $FinalIpa -CompressionLevel Optimal
Pop-Location

$finalSize = [math]::Round((Get-Item $FinalIpa).Length / 1MB, 1)
Write-Host "  ✅ 输出: $FinalIpa ($finalSize MB)" -ForegroundColor Green

# 清理
Remove-Item $WorkDir -Recurse -Force -ErrorAction SilentlyContinue

# ---------- 完成 ----------
Write-Host ""
Write-Host "============================================" -ForegroundColor Cyan
Write-Host "  ✅ 注入完成！" -ForegroundColor Green
Write-Host "============================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "📱 接下来在 iPhone 上操作："
Write-Host ""
Write-Host "  1) 把 IPA 传到 iPhone（微信/AirDrop/文件 App）"
Write-Host "     → 文件 App → 我的 iPhone → 量子科技_抖音LZKJ.ipa"
Write-Host ""
Write-Host "  2) 打开 全能签 App"
Write-Host "     → 底部「下载」Tab"
Write-Host "     → 右上角「文件」按钮"
Write-Host "     → 找到量子科技_抖音LZKJ.ipa"
Write-Host "     → 点「导入」"
Write-Host ""
Write-Host "  3) 切到「已签名」Tab"
Write-Host "     → 选中刚导入的 IPA"
Write-Host "     → 选择你的证书和描述文件"
Write-Host "     → 点「签名」"
Write-Host ""
Write-Host "  4) 签名完成后点「安装」"
Write-Host "     → 允许系统安装"
Write-Host "     → 打开抖音（注入版）"
Write-Host ""
Write-Host "  5) PC 端量子科技 → USB VCam → 连 iPhone 推流"
Write-Host ""
Write-Host "💡 提示：首次安装如果提示未受信任"
Write-Host "     设置 → 通用 → VPN与设备管理 → 信任证书"
Write-Host ""
