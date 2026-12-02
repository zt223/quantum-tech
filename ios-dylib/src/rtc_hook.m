/*
 * rtc_hook.m —— v16 极简四海版！
 *
 * v15.1 诊断已确认：
 *   ✅ IESMMCaptureKit 有 captureOutput:didOutputSampleBuffer:fromConnection:
 *   ✅ setSampleBufferDelegate:queue: 被调，delegate = IESMMCaptureKit
 *   ❌ AVCaptureSessionDidStartRunning 通知没发（race condition）
 *
 * 所以 v16 直接在 setSampleBufferDelegate:queue: 里 hook delegate 类！
 * 极简、直接、1:1 照搬四海的 class_replaceMethod + 别名 selector 保存原始 IMP
 */

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>

#include <os/log.h>
#include "vcam_buffer.h"

static long g_replaced = 0;
static long g_passthrough = 0;

/* 全局字典：delegate class → 原始 didOutput IMP */
static NSMutableDictionary *g_origMap = nil;

/* ============================================================
 * 我们的 didOutput 实现
 * ============================================================ */
static void lzkj_didOutput(id self, SEL _cmd,
                           AVCaptureOutput *output,
                           CMSampleBufferRef sampleBuffer,
                           AVCaptureConnection *connection) {

    Class cls = object_getClass(self);
    NSString *key = NSStringFromClass(cls);
    NSValue *val = g_origMap[key];
    IMP origIMP = val ? (IMP)[val pointerValue] : NULL;

    if (!origIMP) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v16] ⚠️ 没找到 %{public}s 的原始 IMP", key.UTF8String ?: "?");
        return;
    }

    CVPixelBufferRef usbPx = (CVPixelBufferRef)vcam_buffer_pop_latest(NULL);

    if (usbPx) {
        CMVideoFormatDescriptionRef fmt = NULL;
        CMSampleBufferRef newSB = NULL;

        if (CMVideoFormatDescriptionCreateForImageBuffer(
                kCFAllocatorDefault, usbPx, &fmt) == noErr && fmt) {

            CMSampleTimingInfo timing = {
                .duration = CMTimeMake(1, 30),
                .presentationTimeStamp =
                    sampleBuffer ? CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                                 : CMClockGetTime(CMClockGetHostTimeClock()),
                .decodeTimeStamp = kCMTimeInvalid,
            };

            if (CMSampleBufferCreateForImageBuffer(
                    kCFAllocatorDefault, usbPx, true, NULL, NULL, fmt, &timing, &newSB) == noErr
                && newSB) {

                ((void (*)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *))
                 origIMP)(self, _cmd, output, newSB, connection);

                CFRelease(newSB);
                CVBufferRelease(usbPx);
                CFRelease(fmt);

                g_replaced++;
                if ((g_replaced & 0x3F) == 1) {
                    os_log(OS_LOG_DEFAULT, "[lzkj][v16] ✅ 已注入 USB 帧 x%ld", g_replaced);
                }
                return;
            }
            CFRelease(fmt);
        }
        CVBufferRelease(usbPx);
    }

    /* 透传 */
    g_passthrough++;
    if ((g_passthrough & 0x3F) == 1) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v16] didOutput 透传 x%ld (缓冲空)", g_passthrough);
    }

    ((void (*)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *))
     origIMP)(self, _cmd, output, sampleBuffer, connection);
}

/* ============================================================
 * 核心 hook：替换 delegate 类的 didOutput
 * ============================================================ */
static void hook_delegate_class(id delegate) {
    if (!delegate) return;

    Class cls = object_getClass(delegate);
    SEL didOutputSel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
    Method m = class_getInstanceMethod(cls, didOutputSel);

    if (!m) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v16] ⚠️ %{public}s 没实现 didOutput，跳过", class_getName(cls));
        return;
    }

    /* 防重复 */
    NSString *key = NSStringFromClass(cls);
    if (g_origMap[key]) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v16] %{public}s 已经 hook 过了，跳过", class_getName(cls));
        return;
    }

    IMP origIMP = method_getImplementation(m);
    const char *types = method_getTypeEncoding(m);

    os_log(OS_LOG_DEFAULT, "[lzkj][v16] 🎯 准备 hook %{public}s.didOutput  orig IMP=%p",
           class_getName(cls), origIMP);

    /* 1. 注册别名 selector（像四海那样） */
    SEL aliasSel = sel_registerName("vcam_original_captureOutput:didOutputSampleBuffer:fromConnection:");
    class_addMethod(cls, aliasSel, origIMP, types);

    /* 2. 替换！class_replaceMethod */
    IMP oldIMP = class_replaceMethod(cls, didOutputSel, (IMP)lzkj_didOutput, types);

    os_log(OS_LOG_DEFAULT, "[lzkj][v16] 🔧 class_replaceMethod 返回 oldIMP=%p 和 origIMP=%p 匹配=%d",
           oldIMP, origIMP, oldIMP == origIMP);

    /* 3. 存到字典 */
    if (!g_origMap) g_origMap = [NSMutableDictionary new];
    g_origMap[key] = [NSValue valueWithPointer:origIMP];

    os_log(OS_LOG_DEFAULT, "[lzkj][v16] ✅ %{public}s hook 完毕！等待 didOutput 回调...",
           class_getName(cls));
}

/* ============================================================
 * hook setSampleBufferDelegate:queue:
 * v15.1 诊断已确认：抖音确实调了这个方法，delegate = IESMMCaptureKit
 * 所以我们在这里直接 hook delegate 类！
 * ============================================================ */
static IMP g_orig_setDelegateQ = NULL;

static void lzkj_setDelegateQ(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    os_log(OS_LOG_DEFAULT, "[lzkj][v16] 🎯 setSampleBufferDelegate:queue: delegate=%{public}s",
           delegate ? class_getName([delegate class]) : "nil");

    /* 先调原始方法让 delegate 正常设置 */
    if (g_orig_setDelegateQ) {
        ((void (*)(id, SEL, id, dispatch_queue_t))g_orig_setDelegateQ)(
            self, _cmd, delegate, queue);
    }

    /* 立刻 hook 这个 delegate 的类！ */
    if (delegate) {
        hook_delegate_class(delegate);
    }
}

/* ============================================================
 * 安装
 * ============================================================ */

void lzkj_hook_install(void) {
    os_log(OS_LOG_DEFAULT, "[lzkj][v16] ===== 极简四海版开始安装 =====");

    /* 1. hook setSampleBufferDelegate:queue: */
    Class vdo = NSClassFromString(@"AVCaptureVideoDataOutput");
    if (vdo) {
        SEL sel = @selector(setSampleBufferDelegate:queue:);
        Method m = class_getInstanceMethod(vdo, sel);
        if (m) {
            g_orig_setDelegateQ = method_setImplementation(m, (IMP)lzkj_setDelegateQ);
            os_log(OS_LOG_DEFAULT, "[lzkj][v16] ✅ hook setSampleBufferDelegate:queue: → orig=%p", g_orig_setDelegateQ);
        }
    }

    /* 2. 初始化字典 */
    g_origMap = [NSMutableDictionary new];

    /* 3. 延迟 5 秒后，主动扫描 IESMMCaptureKit 类并 hook（双保险）*/
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        Class iesmm = NSClassFromString(@"IESMMCaptureKit");
        if (iesmm) {
            os_log(OS_LOG_DEFAULT, "[lzkj][v16] 🔔 延迟5s后主动 hook IESMMCaptureKit 类");
            /* 直接 hook 类，不需要实例 */
            SEL didOutputSel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
            Method m = class_getInstanceMethod(iesmm, didOutputSel);
            if (m) {
                NSString *key = @"IESMMCaptureKit";
                if (!g_origMap[key]) {
                    IMP origIMP = method_getImplementation(m);
                    const char *types = method_getTypeEncoding(m);
                    SEL aliasSel = sel_registerName("vcam_original_captureOutput:didOutputSampleBuffer:fromConnection:");
                    class_addMethod(iesmm, aliasSel, origIMP, types);
                    IMP oldIMP = class_replaceMethod(iesmm, didOutputSel, (IMP)lzkj_didOutput, types);
                    g_origMap[key] = [NSValue valueWithPointer:origIMP];
                    os_log(OS_LOG_DEFAULT, "[lzkj][v16] 🔧 主动 hook 完成！orig=%p old返回=%p 匹配=%d",
                           origIMP, oldIMP, oldIMP == origIMP);
                } else {
                    os_log(OS_LOG_DEFAULT, "[lzkj][v16] 已经 hook 过了");
                }
            } else {
                os_log(OS_LOG_DEFAULT, "[lzkj][v16] ⚠️ 类里还是没 didOutput 方法");
            }
        } else {
            os_log(OS_LOG_DEFAULT, "[lzkj][v16] ⚠️ 延迟5s后还是找不到 IESMMCaptureKit");
        }
    });

    os_log(OS_LOG_DEFAULT, "[lzkj][v16] ===== 安装完毕！等待 setSampleBufferDelegate:queue: 或延迟扫描 =====");
}
