/*
 * rtc_hook.m —— 抄四海 VCamReplacementController 全套
 *
 * 修复记录：
 * v21 crash: CFRelease() called with NULL —— 根因：
 *   1) associated object 里存的是 calloc 的 C struct（不是 NSObject！）
 *      OBJC_ASSOCIATION_RETAIN_NONATOMIC 对它做 retain → UB！
 *   2) originalImpTable fallback 每次都 calloc 新 state，从不释放
 *      但更关键：MSHookMessageEx 已经 hook 了所有子类的 didOutput，
 *      但只有 hookCaptureDelegate() 里才存 associated object + 原始 IMP
 *      installHookForDeviceClass() 只 hook 类 + 存全局表 → delegate 实例
 *      上没有 associated object → didOutput 进来只能走 fallback → 每次 calloc
 *
 * v22 fix: 用 NSObject 子类 VCamHookState 存 IMP + BOOLs，走标准 ObjC retain
 */

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>

#include <os/log.h>
#include <mach/mach.h>
#include <string.h>
#include "vcam_buffer.h"
#include "substrate.h"

static long g_replaced = 0;
static long g_passthrough = 0;
static long g_repl_err = 0;
static long g_blit_err = 0;

/* 进程常驻内存（MB）——用来观察内存曲线，定位 Jetsam */
static double lzkj_resident_mb(void) {
    struct mach_task_basic_info info;
    mach_msg_type_number_t cnt = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &cnt) != KERN_SUCCESS) return -1;
    return (double)info.resident_size / 1048576.0;
}
static BOOL g_hooks_installed = NO;

/* 面板统计入口（供 panel_ui.m 调用） */
__attribute__((visibility("default"), used))
void lzkj_replacement_stats(long *replaced, long *passthrough, long *err) {
    if (replaced)    *replaced    = __atomic_load_n(&g_replaced, __ATOMIC_RELAXED);
    if (passthrough) *passthrough = __atomic_load_n(&g_passthrough, __ATOMIC_RELAXED);
    if (err)         *err         = __atomic_load_n(&g_repl_err, __ATOMIC_RELAXED);
}

/* 面板「恢复真实相机 / 恢复 USB 画面」开关。
 * 置 1 后 didOutput 直接走原始 IMP（真机画面），不再用 USB 帧。 */
static volatile int g_force_passthrough = 0;

__attribute__((visibility("default"), used))
void lzkj_set_force_passthrough(int on) {
    g_force_passthrough = on ? 1 : 0;
    os_log(OS_LOG_DEFAULT, "[lzkj][panel] %{public}s", on ? "恢复真实相机" : "恢复 USB 画面");
}

__attribute__((visibility("default"), used))
int lzkj_get_force_passthrough(void) {
    return g_force_passthrough;
}

/* ============================================================
 * VCamHookState —— NSObject subclass（修复 v21 crash 的核心！）
 *
 * 之前用 calloc 的 C struct 存 associated object → OBJC_ASSOCIATION_RETAIN
 * 对它发 retain 消息 → isa=0 → UB！改成标准 NSObject 子类就安全了。
 * ============================================================ */
@interface VCamHookState : NSObject {
@public
    IMP originalDidOutputIMP;
    Class delegateClass;
    BOOL replacementEnabled;
}
@end

@implementation VCamHookState
@end

static const void *kForwardedOutputStateKey = &kForwardedOutputStateKey;

/* 全局已知 delegate 列表 —— 抄 knownCaptureDelegates */
static NSMutableArray *g_knownDelegates = nil;
/* 记录原始 IMP 的全局表 —— 按 delegate 实例 key */
static NSMutableDictionary *g_origImpTable = nil;

/* ============================================================
 * 把相机原始帧的附件（核心是相机内参）复制到我们造出来的帧上
 * ------------------------------------------------------------
 * v29 崩溃根因（崩溃栈已确认）：
 *   CFRelease.cold.1 ← CFRelease ← AwemeCore ← lzkj_forwarded_didOutput
 *   asi: "*** CFRelease() called with NULL ***"  → EXC_BREAKPOINT/SIGTRAP
 *
 * veSDK 在 didOutput 里读相机内参（CameraIntrinsicMatrix）后直接 CFRelease，
 * 不做 NULL 判断。我们的帧是 CMSampleBufferCreateForImageBuffer 凭空造的，
 * 没有那份附件 → 拿到 NULL → CFRelease(NULL) → CoreFoundation 断言 → 杀进程。
 * 相机真实帧上有这个附件，所以透传从不崩。
 * ============================================================ */
static void __attribute__((unused)) lzkj_attach_copy_cb(const void *key, const void *value, void *ctx) {
    CMSampleBufferRef dst = (CMSampleBufferRef)ctx;
    if (!key || !value || !dst) return;
    CMSetAttachment(dst, (CFStringRef)key, (CFTypeRef)value, kCMAttachmentMode_ShouldPropagate);
}

static void __attribute__((unused)) lzkj_inherit_camera_attachments(CMSampleBufferRef src, CMSampleBufferRef dst) {
    if (!src || !dst) return;

    /* 1) sample 级附件整份抄过来（相机内参通常就在这里） */
    CFArrayRef sa = CMSampleBufferGetSampleAttachmentsArray(src, false);
    if (sa && CFArrayGetCount(sa) > 0) {
        CFDictionaryRef sd = (CFDictionaryRef)CFArrayGetValueAtIndex(sa, 0);
        if (sd) CFDictionaryApplyFunction(sd, lzkj_attach_copy_cb, dst);
    }

    /* 2) 显式补相机内参：veSDK 必读，缺了就是 CFRelease(NULL) */
    CFStringRef keys[1] = { kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix };
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); ++i) {
        CFTypeRef v = CMGetAttachment(src, keys[i], NULL);
        if (v) CMSetAttachment(dst, keys[i], v, kCMAttachmentMode_ShouldPropagate);
    }

    /* 3) 立即显示，别让下游按相机时间戳排队导致延迟堆积 */
    CMSetAttachment(dst, kCMSampleAttachmentKey_DisplayImmediately,
                    kCFBooleanTrue, kCMAttachmentMode_ShouldPropagate);
}

/* ============================================================
 * 把 USB 帧的像素「写进相机自己的 pixel buffer」
 * ------------------------------------------------------------
 * 参考四海原版的做法：原版 dylib 里 CMSampleBufferCreate / CreateReady /
 * CreateReadyWithImageBuffer / CreateCopyWithNewTiming 的调用点都是 0
 * —— 它从不伪造 CMSampleBuffer，只替换像素内容。
 *
 * 这样附件、格式描述、时间戳全部是相机原生的，veSDK 不会有任何
 * "外来帧"的差异，也就不会出现 CFRelease(NULL) 之类的崩溃。
 * ============================================================ */
static int lzkj_fmt_compatible(OSType a, OSType b) {
    if (a == b) return 1;
    /* 420v / 420f 都是 NV12 双平面，布局一致，只是取值范围不同；
     * 相互写入完全可行（画面差异仅在 range），不需要退化成造帧。 */
    int av = (a == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
              a == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
    int bv = (b == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
              b == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
    return av && bv;
}

/* 单个平面：等比缩放到目标平面，四周补黑边。
 * bpp    —— 每像素采样字节数（Y=1 / UV=2）
 * fill   —— 黑边填充值（limited range: Y=16, UV=128）
 *
 * v32：素材分辨率不再有任何限制。任意尺寸/任意比例都能写进相机 buffer，
 *      等比缩放 + 居中黑边，不变形。同尺寸时走整行 memcpy 快路径。 */
/* 显示模式 / 镜像：面板可切换，作用在「素材帧 → 相机 buffer」这一步。
 *   fill  = 0 完整（等比缩放 + 黑边，绝不裁切）
 *   fill  = 1 填充（等比放大铺满，超出部分裁掉）
 *   mirror= 1 水平镜像 */
static volatile int g_fill_mode = 0;
static volatile int g_mirror_h  = 0;

void lzkj_set_fill_mode(int on) { g_fill_mode = on ? 1 : 0; }
int  lzkj_get_fill_mode(void)   { return g_fill_mode; }
void lzkj_set_mirror(int on)    { g_mirror_h = on ? 1 : 0; }
int  lzkj_get_mirror(void)      { return g_mirror_h; }

static void lzkj_blit_plane_fit(const uint8_t *sp, size_t srow,
                                uint8_t *dp, size_t drow,
                                size_t sw, size_t sh,
                                size_t dw, size_t dh,
                                int bpp, uint8_t fill) {
    if (!sp || !dp || sw == 0 || sh == 0 || dw == 0 || dh == 0) return;

    memset(dp, fill, drow * dh);

    const int cover  = g_fill_mode;
    const int flip   = g_mirror_h;

    size_t newW, newH;
    const int srcWider = ((uint64_t)sw * dh >= (uint64_t)sh * dw);
    if (cover) {
        /* 填充：取较大的缩放比，必然有一边超出目标 */
        if (srcWider) { newH = dh; newW = (size_t)((uint64_t)sw * dh / sh); }
        else          { newW = dw; newH = (size_t)((uint64_t)sh * dw / sw); }
    } else {
        /* 完整：取较小的缩放比，必然有一边留黑边 */
        if (srcWider) { newW = dw; newH = (size_t)((uint64_t)sh * dw / sw); }
        else          { newH = dh; newW = (size_t)((uint64_t)sw * dh / sh); }
    }
    if (newW == 0 || newH == 0) return;
    /* 极端比例保护：放大超过 4 倍既没意义又吃 CPU */
    if (newW > dw * 4) newW = dw * 4;
    if (newH > dh * 4) newH = dh * 4;

    /* 快路径：正好铺满且不镜像 —— 直接整行 memcpy */
    if (!flip && newW == sw && newH == sh && newW == dw && newH == dh) {
        size_t want = sw * (size_t)bpp;
        size_t n = want < drow ? want : drow;
        for (size_t y = 0; y < sh; ++y) memcpy(dp + y * drow, sp + y * srow, n);
        return;
    }

    const long ox = ((long)dw - (long)newW) / 2;
    const long oy = ((long)dh - (long)newH) / 2;

    /* 裁剪到目标范围内（填充模式下 ox/oy 为负） */
    long x0 = ox < 0 ? 0 : ox;
    long y0 = oy < 0 ? 0 : oy;
    long x1 = (ox + (long)newW) > (long)dw ? (long)dw : ox + (long)newW;
    long y1 = (oy + (long)newH) > (long)dh ? (long)dh : oy + (long)newH;
    if (x1 <= x0 || y1 <= y0) return;

    const uint64_t stepX = ((uint64_t)sw << 32) / newW;
    const uint64_t stepY = ((uint64_t)sh << 32) / newH;

    for (long y = y0; y < y1; ++y) {
        size_t sy = (size_t)(((uint64_t)(y - oy) * stepY) >> 32);
        const uint8_t *s = sp + sy * srow;
        uint8_t *d = dp + (size_t)y * drow + (size_t)x0 * (size_t)bpp;
        size_t out = 0;
        for (long x = x0; x < x1; ++x, ++out) {
            size_t lx = (size_t)(x - ox);
            if (flip) lx = newW - 1 - lx;
            size_t sx = (size_t)(((uint64_t)lx * stepX) >> 32);
            if (bpp == 1) {
                d[out] = s[sx];
            } else {
                d[out * 2]     = s[sx * 2];
                d[out * 2 + 1] = s[sx * 2 + 1];
            }
        }
    }
}

static int lzkj_blit_pixels(CVPixelBufferRef src, CVPixelBufferRef dst) {
    if (!src || !dst) return -1;
    if (!lzkj_fmt_compatible(CVPixelBufferGetPixelFormatType(src),
                             CVPixelBufferGetPixelFormatType(dst))) return -2;

    size_t sw = CVPixelBufferGetWidth(src),  sh = CVPixelBufferGetHeight(src);
    size_t dw = CVPixelBufferGetWidth(dst),  dh = CVPixelBufferGetHeight(dst);
    if (sw == 0 || sh == 0 || dw == 0 || dh == 0) return -3;

    CVReturn r1 = CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    if (r1 != kCVReturnSuccess) return -4;
    CVReturn r2 = CVPixelBufferLockBaseAddress(dst, 0);
    if (r2 != kCVReturnSuccess) {
        CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
        return -5;
    }

    if (CVPixelBufferIsPlanar(src) && CVPixelBufferIsPlanar(dst)) {
        size_t np = CVPixelBufferGetPlaneCount(src);
        size_t npd = CVPixelBufferGetPlaneCount(dst);
        if (npd < np) np = npd;
        for (size_t p = 0; p < np; ++p) {
            const uint8_t *sp = CVPixelBufferGetBaseAddressOfPlane(src, p);
            uint8_t *dp       = CVPixelBufferGetBaseAddressOfPlane(dst, p);
            if (!sp || !dp) continue;
            lzkj_blit_plane_fit(sp,
                                CVPixelBufferGetBytesPerRowOfPlane(src, p),
                                dp,
                                CVPixelBufferGetBytesPerRowOfPlane(dst, p),
                                CVPixelBufferGetWidthOfPlane(src, p),
                                CVPixelBufferGetHeightOfPlane(src, p),
                                CVPixelBufferGetWidthOfPlane(dst, p),
                                CVPixelBufferGetHeightOfPlane(dst, p),
                                p == 0 ? 1 : 2,
                                p == 0 ? 16 : 128);
        }
    } else if (!CVPixelBufferIsPlanar(src) && !CVPixelBufferIsPlanar(dst)) {
        const uint8_t *sp = CVPixelBufferGetBaseAddress(src);
        uint8_t *dp       = CVPixelBufferGetBaseAddress(dst);
        size_t srow = CVPixelBufferGetBytesPerRow(src);
        size_t drow = CVPixelBufferGetBytesPerRow(dst);
        int bpp = (sw > 0 && (srow % sw) == 0) ? (int)(srow / sw) : 4;
        if (bpp < 1) bpp = 4;
        lzkj_blit_plane_fit(sp, srow, dp, drow, sw, sh, dw, dh, bpp, 0);
    } else {
        CVPixelBufferUnlockBaseAddress(dst, 0);
        CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
        return -6;   /* 平面性不一致（一边 planar 一边 packed） */
    }

    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    return 0;
}

/* ============================================================
 * lzkj_forwarded_didOutput —— 抄 VCamForwardedVideoDelegate.didOutput
 * ============================================================ */
static void lzkj_forwarded_didOutput(id self, SEL _cmd,
                                      AVCaptureOutput *output,
                                      CMSampleBufferRef sampleBuffer,
                                      AVCaptureConnection *connection) {

    /* 1. 从 associated object 拿 state —— 必须是 NSObject！ */
    VCamHookState *state = objc_getAssociatedObject(self, kForwardedOutputStateKey);
    if (!state) {
        /* 兜底：从全局表按 Class 找 */
        Class cls = object_getClass(self);
        NSString *key = NSStringFromClass(cls);
        NSValue *val = g_origImpTable[key];
        if (val) {
            state = [VCamHookState new];
            state->originalDidOutputIMP = (IMP)[val pointerValue];
            state->delegateClass = cls;
            state->replacementEnabled = YES;
            /* 存 associated object，下次就走快路径 */
            objc_setAssociatedObject(self, kForwardedOutputStateKey,
                                     state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            os_log(OS_LOG_DEFAULT, "[lzkj][v22] 🛟 fallback 创建 state for %s", class_getName(cls));
        }
    }

    if (!state || !state->originalDidOutputIMP) {
        /* 兜底：沿 superclass 链查 g_origImpTable */
        Class cls = object_getClass(self);
        IMP origIMP = NULL;
        while (cls) {
            NSString *key = NSStringFromClass(cls);
            NSValue *val = g_origImpTable[key];
            if (val) {
                origIMP = (IMP)[val pointerValue];
                break;
            }
            cls = class_getSuperclass(cls);
        }

        if (origIMP) {
            /* 找到 → 动态创建 state + 存 associated object（下次快路径）*/
            state = [VCamHookState new];
            state->originalDidOutputIMP = origIMP;
            state->delegateClass = object_getClass(self);
            state->replacementEnabled = YES;
            objc_setAssociatedObject(self, kForwardedOutputStateKey,
                                     state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            os_log(OS_LOG_DEFAULT, "[lzkj][v25] 🛟 superclass 链找到 IMP for %s",
                   class_getName(object_getClass(self)));
        } else {
            /* 💀 superclass 链也找不到 → 说明 MSHookMessageEx hook 了但我们完全丢了 original IMP
             * 这种情况**绝对不能 return 吞帧**！
             * 先尝试从 runtime 直接找 superclass 的 didOutput IMP（但可能已经被我们改了）
             * 最保险：直接透传 sampleBuffer，但问题是我们不知道 original IMP...
             * 等等——MSHookMessageEx 改的是 IMP，但 original IMP 应该在 hook 时存了！
             * 让我再从全局表的所有 entries 里找任何能 work 的 IMP...
             * 
             * 实际上：如果 hookCaptureDelegate 或 installHookForDeviceClass hook 过某个类，
             * oldIMP 应该已经存到全局表了（按 hook 时传的 base 类名 key）。
             * 只是当前 delegate 实例的 superclass 链上可能没有那个 key。
             * 
             * 最坏情况：遍历全局表所有 IMP，用第一个！反正都是 didOutput 的 original IMP
             */
            os_log(OS_LOG_DEFAULT, "[lzkj][v25] 💀 superclass 链也找不到！遍历全局表");
            for (NSString *k in g_origImpTable.allKeys) {
                NSValue *val = g_origImpTable[k];
                IMP p = (IMP)[val pointerValue];
                if (p && p != (IMP)lzkj_forwarded_didOutput) {
                    origIMP = p;
                    os_log(OS_LOG_DEFAULT, "[lzkj][v25] 🛟 全局表兜底，用 key=%s 的 IMP", k.UTF8String);
                    break;
                }
            }
            if (!origIMP) {
                /* 彻底找不到！但 MSHookMessageEx 已经把这个类的 didOutput IMP 改成我们的了
                 * 我们只能 return... 但这会吞帧！
                 * 等等——我们能反过来调用 original IMP 吗？不行，因为不知道。
                 * 只能透传 sampleBuffer 给 original... 但 original IMP 就是我们自己！
                 * 无限递归！
                 * 
                 * 唯一办法：尝试从 runtime 里找 method list 里有没有 alias selector
                 * （如果原版用 alias selector 存了 original）
                 * 或者：遍历 superclass，找 class_getInstanceMethod 的 IMP
                 * 
                 * 但 class_getInstanceMethod 会返回我们的 IMP（因为我们改了）...
                 * 
                 * 好吧！既然走到这里说明我们完全没存 original IMP。
                 * 但 didOutput 是 AVCaptureVideoDataOutput 的 delegate 方法，
                 * 原始 delegate 的 didOutput 是做摄像头帧处理的。
                 * 如果我们调不了 original IMP → 只能丢帧...
                 * 
                 * 所以**最关键的是保证 hook 时 original IMP 一定存好**！
                 * 让我在 hookCaptureDelegate 里加更强的保证...
                 * 
                 * 现在：如果 origIMP 还是 NULL → 彻底完蛋。return 但打日志让用户知道。
                 */
                os_log(OS_LOG_DEFAULT, "[lzkj][v25] 🔥🔥🔥 彻底找不到 original IMP！只能 return 吞帧！");
                /* 但等等！如果我们 return → 帧被吞 → 黑屏！
                 * 有没有办法不走 return？
                 * 
                 * 试试：遍历 superclass，跳过我们的 class 链，找 NSObject 上有没有 didOutput...
                 * NSObject 没有 didOutput，AVCaptureSession 也没有。
                 * 
                 * 实际上唯一可能：MSHookMessageEx hook 时 hook 的 base 类（比如 AVCaptureVideoDataOutput）
                 * 根本没有 didOutput，我们只是 hook 了 setSampleBufferDelegate。
                 * 然后 hook setSampleBufferDelegate 时拿到的 delegate 实例 → 调 hookCaptureDelegate →
                 * MSHookMessageEx(delegate.class, didOutput, ...) → hook 成功 → oldIMP 存到全局表
                 * 全局表 key = NSStringFromClass(delegate.class)
                 * 
                 * 那为什么 delegate 实例自己的 associated object 没存？
                 * 哦！hookCaptureDelegate 里 MSHookMessageEx 可能返回 NO？
                 * 让我检查 MSHookMessageEx 返回 NO 的情况：base 类没有 didOutput Method → 返回 NO
                 * 如果 delegate.class 本身没有 didOutput，但 superclass 有 → class_getInstanceMethod 能找到 → MSHookMessageEx 返回 YES
                 * 
                 * 所以理论上 hookCaptureDelegate 里 MSHookMessageEx 应该返回 YES → oldIMP 存到全局表 →
                 * delegate 实例 associated object 存 state。
                 * 
                 * 那 state 不存在的唯一可能：hookCaptureDelegate 根本没被调！
                 * 也就是 setSampleBufferDelegate:queue: 的 hook 没触发！
                 * 为什么？
                 * 
                 * 等等！抖音会不会是手动设置 sampleBufferDelegate？不是调 setSampleBufferDelegate:queue:？
                 * 会不会是直接 setValue:forKey: 或者是ivar 设置 _sampleBufferDelegate？
                 * 那我们 hook 的 setSampleBufferDelegate:queue: 就不会被触发！
                 * 
                 * 这就是关键漏洞！
                 */
                /* 现在这种情况：MSHookMessageEx 已经把 didOutput IMP 改成我们的了，
                 * 但我们没存 original IMP → 彻底完蛋。
                 * 只能 return 吞帧。但至少打清楚日志。
                 */
                return;  // 🔥 这种情况才 return！因为真的找不到 original IMP
            }
            state = [VCamHookState new];
            state->originalDidOutputIMP = origIMP;
            state->delegateClass = object_getClass(self);
            state->replacementEnabled = YES;
            objc_setAssociatedObject(self, kForwardedOutputStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }

    /* 2. 查 USB 缓冲 */
    CVPixelBufferRef usbPx = (CVPixelBufferRef)vcam_buffer_pop_latest(NULL);

    /* 3. 首选路径（对齐四海原版）：把像素写进相机自己的 pixel buffer，
     *    然后用「原始 sampleBuffer」投递 —— 附件/格式/时间戳全原生，
     *    下游拿到的就是一帧正常相机帧，不存在任何外来对象。 */
    if (usbPx && state->replacementEnabled && !g_force_passthrough && sampleBuffer) {
        CVImageBufferRef camPx = CMSampleBufferGetImageBuffer(sampleBuffer);
        int rc = lzkj_blit_pixels(usbPx, (CVPixelBufferRef)camPx);

        if (rc == 0) {
            typedef void (*DidOutputFn)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *);
            ((DidOutputFn)state->originalDidOutputIMP)(self, _cmd, output, sampleBuffer, connection);

            ++g_replaced;
            if (g_replaced == 1 || (g_replaced % 100) == 0) {
                size_t uw = CVPixelBufferGetWidth(usbPx), uh = CVPixelBufferGetHeight(usbPx);
                size_t cw = camPx ? CVPixelBufferGetWidth((CVPixelBufferRef)camPx) : 0;
                size_t ch = camPx ? CVPixelBufferGetHeight((CVPixelBufferRef)camPx) : 0;
                os_log(OS_LOG_DEFAULT, "[lzkj][v32] ✅ 写入相机帧 #%ld USB=%zux%zu 相机=%zux%zu %{public}s mem=%.0fMB",
                       g_replaced, uw, uh, cw, ch,
                       (uw == cw && uh == ch) ? "直写" : "等比缩放",
                       lzkj_resident_mb());
            }
            CVBufferRelease(usbPx);
            return;
        }

        ++g_blit_err;
        if (g_blit_err <= 3 || (g_blit_err % 60) == 0) {
            os_log(OS_LOG_DEFAULT,
                   "[lzkj][v32] ⚠️ 写入相机帧失败 rc=%d USB=%zux%zu pf=%u 相机=%zux%zu pf=%u → 透传真机画面(#%ld)",
                   rc,
                   CVPixelBufferGetWidth(usbPx), CVPixelBufferGetHeight(usbPx),
                   (unsigned)CVPixelBufferGetPixelFormatType(usbPx),
                   camPx ? CVPixelBufferGetWidth((CVPixelBufferRef)camPx) : 0,
                   camPx ? CVPixelBufferGetHeight((CVPixelBufferRef)camPx) : 0,
                   camPx ? (unsigned)CVPixelBufferGetPixelFormatType((CVPixelBufferRef)camPx) : 0,
                   g_blit_err);
        }
    }

    /* v32：写像素失败（格式不兼容等）→ 不伪造 CMSampleBuffer，直接透传真机画面。
     * 伪造帧是 v21~v30 全部崩溃/黑屏的根源，四海原版从不这么做。 */
    if (usbPx) CVBufferRelease(usbPx);


    /* 3. 透传原始 sampleBuffer */
    ++g_passthrough;
    if (g_passthrough % 100 == 0) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v32] 📤 透传 #%ld (未替换)", g_passthrough);
    }
    typedef void (*DidOutputFn)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *);
    ((DidOutputFn)state->originalDidOutputIMP)(self, _cmd, output, sampleBuffer, connection);
}

/* ============================================================
 * hookCaptureDelegate —— 对单个 delegate 实例 hook + 存 state
 * ============================================================ */
static void hookCaptureDelegate(id delegate) {
    if (!delegate) return;

    Class cls = object_getClass(delegate);
    SEL didOutputSel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);

    /* 防重入：associated object 有 state 就跳过 */
    VCamHookState *exist = objc_getAssociatedObject(delegate, kForwardedOutputStateKey);
    if (exist && exist->originalDidOutputIMP) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v22] skip %s (already hooked)", class_getName(cls));
        return;
    }

    Method m = class_getInstanceMethod(cls, didOutputSel);
    if (!m) {
        /* 类没有 didOutput 方法 → 找 superclass 有没有
         * 但 MSHookMessageEx 会遍历子类，所以直接 hook class */
        os_log(OS_LOG_DEFAULT, "[lzkj][v22] ⚠️ %s 没有 didOutput，尝试 hook 所有子类", class_getName(cls));
        /* 继续：MSHookMessageEx 内部会 hook 所有子类 */
    }

    IMP oldIMP = NULL;
    BOOL ok = MSHookMessageEx(cls, didOutputSel, (IMP)lzkj_forwarded_didOutput, &oldIMP);

    os_log(OS_LOG_DEFAULT, "[lzkj][v22] 🎯 MSHookMessageEx(%s, didOutput) ok=%d oldIMP=%p",
           class_getName(cls), ok, oldIMP);

    if (ok && oldIMP) {
        /* NSObject state！不是 calloc struct！*/
        VCamHookState *state = [VCamHookState new];
        state->originalDidOutputIMP = oldIMP;
        state->delegateClass = cls;
        state->replacementEnabled = YES;
        objc_setAssociatedObject(delegate, kForwardedOutputStateKey,
                                 state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        /* 全局表也存一份（按类名） */
        if (!g_origImpTable) g_origImpTable = [NSMutableDictionary new];
        NSString *key = NSStringFromClass(cls);
        if (!g_origImpTable[key]) {
            g_origImpTable[key] = [NSValue valueWithPointer:oldIMP];
        }

        /* knownCaptureDelegates 列表 */
        if (!g_knownDelegates) g_knownDelegates = [NSMutableArray new];
        if (![g_knownDelegates containsObject:delegate]) {
            [g_knownDelegates addObject:delegate];
        }

        os_log(OS_LOG_DEFAULT, "[lzkj][v22] ✅ %s hook 完毕！state=%p", class_getName(cls), state);
    }
}

/* ============================================================
 * installHookForDeviceClass —— hook 抖音内部类（IESMMCaptureKit 等）
 * 关键：这里也要把 state 存到全局表，给 fallback 用
 * ============================================================ */
static void installHookForDeviceClass(Class cls) {
    if (!cls) return;
    os_log(OS_LOG_DEFAULT, "[lzkj][v22] installHookForDeviceClass: %s", class_getName(cls));

    SEL didOutputSel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
    Method m = class_getInstanceMethod(cls, didOutputSel);
    if (m) {
        IMP oldIMP = NULL;
        BOOL ok = MSHookMessageEx(cls, didOutputSel, (IMP)lzkj_forwarded_didOutput, &oldIMP);
        if (ok && oldIMP) {
            if (!g_origImpTable) g_origImpTable = [NSMutableDictionary new];
            NSString *key = NSStringFromClass(cls);
            if (!g_origImpTable[key]) {
                g_origImpTable[key] = [NSValue valueWithPointer:oldIMP];
                os_log(OS_LOG_DEFAULT, "[lzkj][v22]   ✅ %s oldIMP=%p 存入全局表", class_getName(cls), oldIMP);
            }
        } else {
            os_log(OS_LOG_DEFAULT, "[lzkj][v22]   MSHookMessageEx ok=%d oldIMP=%p", ok, oldIMP);
        }
    } else {
        /* 类本身没有 didOutput，但可能有实例，让 hookCaptureDelegate 处理 */
        os_log(OS_LOG_DEFAULT, "[lzkj][v22]   %s 没有 didOutput 方法（正常，抖音在子类里实现）", class_getName(cls));
    }
}

/* ============================================================
 * collectOutputsFromSession —— 抄 collectOutputsFromSession:
 * ============================================================ */
static void collectOutputsFromSession(AVCaptureSession *session) {
    if (!session) return;
    os_log(OS_LOG_DEFAULT, "[lzkj][v22] 📹 collectOutputsFromSession:");
    for (AVCaptureOutput *out in session.outputs) {
        if ([out isKindOfClass:[AVCaptureVideoDataOutput class]]) {
            AVCaptureVideoDataOutput *vdo = (AVCaptureVideoDataOutput *)out;
            id delegate = vdo.sampleBufferDelegate;
            os_log(OS_LOG_DEFAULT, "[lzkj][v22]   VideoDataOutput.delegate=%s",
                   delegate ? class_getName([delegate class]) : "nil");
            if (delegate) hookCaptureDelegate(delegate);
        }
    }
}

/* refreshKnownOutputs —— 抄 refreshKnownOutputs */
static void refreshKnownOutputs(void) {
    os_log(OS_LOG_DEFAULT, "[lzkj][v22] refreshKnownOutputs (known=%lu)",
           (unsigned long)g_knownDelegates.count);
    for (id del in g_knownDelegates) {
        hookCaptureDelegate(del);
    }
}

/* ============================================================
 * hook setSampleBufferDelegate:queue:
 * ============================================================ */
static IMP g_orig_setDelegateQ = NULL;

static void lzkj_setDelegateQ(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    os_log(OS_LOG_DEFAULT, "[lzkj][v22] 🎯 setSampleBufferDelegate:queue: → %s",
           delegate ? class_getName([delegate class]) : "nil");

    if (g_orig_setDelegateQ) {
        ((void (*)(id, SEL, id, dispatch_queue_t))g_orig_setDelegateQ)(self, _cmd, delegate, queue);
    }
    if (delegate) hookCaptureDelegate(delegate);
}

/* ============================================================
 * AVCaptureSessionDidStartRunning 通知
 * ============================================================ */
static void onSessionDidStartRunning(NSNotification *note) {
    os_log(OS_LOG_DEFAULT, "[lzkj][v22] 📣 AVCaptureSessionDidStartRunning！");
    collectOutputsFromSession(note.object);
    refreshKnownOutputs();
}

/* ============================================================
 * installHookIfNeeded —— 抄单例防重入
 * ============================================================ */
static void installHookIfNeeded(void) {
    if (g_hooks_installed) return;
    g_hooks_installed = YES;

    os_log(OS_LOG_DEFAULT, "[lzkj][v22] ===== installHookIfNeeded =====");

    /* 1. hook setSampleBufferDelegate:queue: */
    Class vdo = NSClassFromString(@"AVCaptureVideoDataOutput");
    if (vdo) {
        SEL sel = @selector(setSampleBufferDelegate:queue:);
        BOOL ok = MSHookMessageEx(vdo, sel, (IMP)lzkj_setDelegateQ, (IMP *)&g_orig_setDelegateQ);
        os_log(OS_LOG_DEFAULT, "[lzkj][v22] %s MSHookMessageEx(AVCaptureVideoDataOutput, setSampleBufferDelegate:queue:) orig=%p",
               ok ? "✅" : "❌", g_orig_setDelegateQ);
    }

    /* 2. 监听 AVCaptureSessionDidStartRunningNotification */
    [[NSNotificationCenter defaultCenter] addObserverForName:AVCaptureSessionDidStartRunningNotification
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *n) { onSessionDidStartRunning(n); }];
    os_log(OS_LOG_DEFAULT, "[lzkj][v22] ✅ 监听 AVCaptureSessionDidStartRunningNotification");

    /* 3. 主动 hook 抖音内部类（IESMMCaptureKit）*/
    Class iesmm = NSClassFromString(@"IESMMCaptureKit");
    if (iesmm) {
        installHookForDeviceClass(iesmm);
    }

    /* 4. 延迟 10s 后 refreshKnownOutputs */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        Class iesmm2 = NSClassFromString(@"IESMMCaptureKit");
        if (iesmm2) installHookForDeviceClass(iesmm2);
        refreshKnownOutputs();
    });

    os_log(OS_LOG_DEFAULT, "[lzkj][v22] ===== 安装完毕 =====");
}

/* ============================================================
 * 外部入口
 * ============================================================ */
void lzkj_hook_install(void) {
    installHookIfNeeded();
}

/* ============================================================
 * +load 入口已统一到 vcam_bridge.m 的 LZKJLoadHookTrigger
 * ============================================================
 * v22 曾在此处另建同名类做"延迟 2s 双重保险"，导致与 vcam_bridge.m
 * 的 LZKJLoadHookTrigger 重复符号 → ld 报 duplicate symbol，CI 一直失败。
 * v25 起 vcam_bridge.m 的 +load 已直接调 VCamLocalVideoV2LoadMarker
 * （内含 usb_direct_start + vtb_decoder_init + lzkj_hook_install），
 * 功能完全覆盖此处的延迟保险，故删除以消除重复符号。
 * ============================================================ */
