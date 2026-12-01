/*
 * rtc_hook.m —— v15 四海 1:1 复刻！
 *
 * 极简、直接、和四海一模一样：
 *   1. 监听 AVCaptureSessionDidStartRunningNotification
 *   2. 通知回调里遍历 session.outputs
 *   3. 对每个 AVCaptureVideoDataOutput，拿它的 delegate
 *   4. 用 class_replaceMethod 替换 delegate 类的 captureOutput:didOutputSampleBuffer:fromConnection:
 *   5. 原始 IMP 用 class_addMethod 注册别名 vcam_original_captureOutput:... 保存
 */

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>

#include <os/log.h>
#include "vcam_buffer.h"

static long g_replaced_frames = 0;
static long g_passthrough     = 0;

/* ============================================================
 * 全局映射：delegate class → 原始 didOutput IMP
 * （四海用 associated object，我们先用全局字典也一样）
 * ============================================================ */
static NSMutableDictionary *g_origIMPMap = nil;  // { NSString: Class → IMP }

/* 别名 selector 名（和四海一样） */
static const char *kAliasSelName = "vcam_original_captureOutput:didOutputSampleBuffer:fromConnection:";

/* ============================================================
 * 我们替换后的 didOutput 实现
 * （四海的 VCamForwardedVideoDelegate）
 * ============================================================ */
static void lzkj_didOutput(id self, SEL _cmd,
                           AVCaptureOutput *output,
                           CMSampleBufferRef sampleBuffer,
                           AVCaptureConnection *connection) {

    /* 1. 从全局字典拿这个类的原始 IMP */
    Class cls = object_getClass(self);
    NSString *key = NSStringFromClass(cls);
    NSValue *impVal = g_origIMPMap[key];
    IMP origIMP = impVal ? (IMP)[impVal pointerValue] : NULL;

    if (!origIMP) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v15] ⚠️ 没找到 %{public}s 的原始 IMP，跳过", key.UTF8String ?: "?");
        return;
    }

    /* 2. 查 USB 帧缓冲 */
    CVPixelBufferRef usbPx = (CVPixelBufferRef)vcam_buffer_pop_latest(NULL);

    if (usbPx) {
        /* 3a. 构造新的 CMSampleBuffer */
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

                /* 4a. 调原始 IMP，传入 USB 帧 */
                ((void (*)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *))
                 origIMP)(self, _cmd, output, newSB, connection);

                CFRelease(newSB);
                CVBufferRelease(usbPx);
                CFRelease(fmt);

                g_replaced_frames++;
                if ((g_replaced_frames & 0x3F) == 1) {
                    os_log(OS_LOG_DEFAULT, "[lzkj][v15] ✅ 已注入 USB 帧 x%ld", g_replaced_frames);
                }
                return;
            }
            CFRelease(fmt);
        }
        CVBufferRelease(usbPx);
    }

    /* 3b. 缓冲空 → 透传系统帧 */
    g_passthrough++;
    if ((g_passthrough & 0x3F) == 1) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v15] didOutput 透传 x%ld (缓冲空)", g_passthrough);
    }

    /* 4b. 调原始 IMP，传入系统帧 */
    ((void (*)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *))
     origIMP)(self, _cmd, output, sampleBuffer, connection);
}

/* ============================================================
 * 核心 hook：替换 delegate 类的 captureOutput:didOutputSampleBuffer:fromConnection:
 * 和四海一模一样！
 * ============================================================ */
static void lzkj_hook_delegate(id delegate, AVCaptureOutput *output) {
    if (!delegate) return;

    Class cls = object_getClass(delegate);
    SEL didOutputSel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
    Method m = class_getInstanceMethod(cls, didOutputSel);

    if (!m) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v15] ⚠️ %{public}s 没实现 didOutput（不支持视频？）",
               class_getName(cls));
        return;
    }

    /* 防重复 */
    NSString *key = NSStringFromClass(cls);
    if (g_origIMPMap[key]) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v15] %{public}s 已经 hook 过了", class_getName(cls));
        return;
    }

    /* 1. 保存原始 IMP + 注册别名 selector */
    const char *types = method_getTypeEncoding(m);
    IMP origIMP = method_getImplementation(m);

    os_log(OS_LOG_DEFAULT, "[lzkj][v15] 🎯 hook %{public}s.didOutput  orig IMP=%p",
           class_getName(cls), origIMP);

    /* 注册别名（像四海那样！）——让原始方法也能通过别名被调 */
    SEL aliasSel = sel_registerName(kAliasSelName);
    class_addMethod(cls, aliasSel, origIMP, types);

    /* 2. 替换！class_replaceMethod */
    IMP newIMP = class_replaceMethod(cls, didOutputSel, (IMP)lzkj_didOutput, types);

    /* class_replaceMethod 返回被替换下来的旧 IMP，应该和我们之前存的 origIMP 一致 */
    os_log(OS_LOG_DEFAULT, "[lzkj][v15] 🔧 class_replaceMethod 成功！oldIMP=%p orig=%p match=%d",
           newIMP, origIMP, newIMP == origIMP);

    /* 3. 存到字典里 */
    if (!g_origIMPMap) g_origIMPMap = [NSMutableDictionary new];
    g_origIMPMap[key] = [NSValue valueWithPointer:origIMP];

    os_log(OS_LOG_DEFAULT, "[lzkj][v15] ✅ %{public}s hook 完毕！等待 didOutput 回调...",
           class_getName(cls));
}

/* ============================================================
 * 扫描 AVCaptureSession.outputs（和四海 collectOutputsFromSession: 一样）
 * ============================================================ */
static void lzkj_scan_session_outputs(AVCaptureSession *session) {
    os_log(OS_LOG_DEFAULT, "[lzkj][v15] 🔍 扫描 session.outputs (count=%lu)",
           (unsigned long)session.outputs.count);

    for (AVCaptureOutput *output in session.outputs) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v15]   output: %{public}s",
               class_getName([output class]));

        if ([output isKindOfClass:[AVCaptureVideoDataOutput class]]) {
            AVCaptureVideoDataOutput *vdo = (AVCaptureVideoDataOutput *)output;
            id delegate = vdo.sampleBufferDelegate;
            os_log(OS_LOG_DEFAULT, "[lzkj][v15]     → delegate = %{public}s",
                   delegate ? class_getName([delegate class]) : "nil");

            if (delegate) {
                lzkj_hook_delegate(delegate, output);
            } else {
                os_log(OS_LOG_DEFAULT, "[lzkj][v15]     ⚠️ delegate 是 nil");
            }
        }
    }
}

/* ============================================================
 * 四海监听的通知回调！
 * _AVCaptureSessionDidStartRunningNotification
 * ============================================================ */
static void lzkj_onSessionStarted(NSNotification *note) {
    AVCaptureSession *session = (AVCaptureSession *)note.object;
    os_log(OS_LOG_DEFAULT, "[lzkj][v15] 🔔 AVCaptureSessionDidStartRunningNotification! session=%p", session);

    if (session && [session isKindOfClass:[AVCaptureSession class]]) {
        lzkj_scan_session_outputs(session);
    }

    /* 再等 0.5s 扫一次（保险——有些 App 在 startRunning 内部才设 delegate） */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (session) lzkj_scan_session_outputs(session);
    });

    /* 再等 2s 扫一次（更保险） */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (session) lzkj_scan_session_outputs(session);
    });
}

/* ============================================================
 * 同时 hook setSampleBufferDelegate:queue: —— 也扫一遍
 * （这样不管是 startRunning 通知先到还是 delegate 先设，都能覆盖）
 * ============================================================ */
static IMP g_orig_setDelegateQ = NULL;

static void lzkj_setDelegateQ(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    os_log(OS_LOG_DEFAULT, "[lzkj][v15] 🎯 setSampleBufferDelegate:queue: delegate=%{public}s",
           delegate ? class_getName([delegate class]) : "nil");

    /* 先调原始方法让 delegate 正常设置 */
    if (g_orig_setDelegateQ) {
        ((void (*)(id, SEL, id, dispatch_queue_t))g_orig_setDelegateQ)(
            self, _cmd, delegate, queue);
    }

    /* 立刻 hook 这个 delegate 的类 */
    if (delegate) {
        lzkj_hook_delegate(delegate, self);
    }
}

/* ============================================================
 * 安装 —— 极简！
 * ============================================================ */

void lzkj_hook_install(void) {
    os_log(OS_LOG_DEFAULT, "[lzkj][v15] ===== 开始安装 hook =====");

    /* 1. 监听 AVCaptureSessionDidStartRunningNotification（四海的核心！） */
    [[NSNotificationCenter defaultCenter]
        addObserverForName:AVCaptureSessionDidStartRunningNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:lzkj_onSessionStarted];

    os_log(OS_LOG_DEFAULT, "[lzkj][v15] ✅ 监听 AVCaptureSessionDidStartRunningNotification");

    /* 2. 同时 hook setSampleBufferDelegate:queue:（双保险） */
    Class vdo = NSClassFromString(@"AVCaptureVideoDataOutput");
    if (vdo) {
        SEL sel = @selector(setSampleBufferDelegate:queue:);
        Method m = class_getInstanceMethod(vdo, sel);
        if (m) {
            g_orig_setDelegateQ = method_setImplementation(m, (IMP)lzkj_setDelegateQ);
            os_log(OS_LOG_DEFAULT, "[lzkj][v15] ✅ hook setSampleBufferDelegate:queue: → orig=%p", g_orig_setDelegateQ);
        }
    }

    /* 3. 初始化字典 */
    g_origIMPMap = [NSMutableDictionary new];

    os_log(OS_LOG_DEFAULT, "[lzkj][v15] ===== hook 安装完毕！等待 session 启动或 delegate 设置 =====");
}
