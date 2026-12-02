/*
 * rtc_hook.m —— 1:1 复刻四海 VCamReplacementController
 *
 * 抄的内容（全部可抄）：
 * ✅ libhooker 的 MSHookMessageEx（BSD License，mini_substrate.c 已实现）
 * ✅ hook setSampleBufferDelegate:queue: 时机 + AVCaptureSessionDidStartRunningNotification 双触发
 * ✅ collectOutputsFromSession: 遍历 session.outputs 找所有 AVCaptureVideoDataOutput
 * ✅ hookCaptureDelegate: —— class_replaceMethod 替换 didOutput + class_addMethod 注册别名 selector
 * ✅ VCamForwardedOutputState（associated object 存原始 IMP）
 * ✅ MSHookMessageEx 内部遍历所有子类（解决 KVO 子类问题！）
 * ✅ installHookIfNeeded 防重入单例模式
 */

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>

#include <os/log.h>
#include "vcam_buffer.h"
#include "substrate.h"

static long g_replaced = 0;
static long g_passthrough = 0;
static BOOL g_hooks_installed = NO;

/* ============================================================
 * VCamForwardedOutputState —— 抄四海的 VCamForwardedOutputState
 * associated object 绑定到每个 delegate 对象，存原始 IMP
 * ============================================================ */
typedef struct {
    IMP originalDidOutputIMP;
    Class delegateClass;
    BOOL replacementEnabled;
} ForwardedOutputState;

static const void *kForwardedOutputStateKey = &kForwardedOutputStateKey;

static ForwardedOutputState *get_or_create_state(id delegate) {
    ForwardedOutputState *state = (ForwardedOutputState *)objc_getAssociatedObject(delegate, kForwardedOutputStateKey);
    if (!state) {
        state = (ForwardedOutputState *)calloc(1, sizeof(ForwardedOutputState));
        state->delegateClass = object_getClass(delegate);
        state->replacementEnabled = YES;
        objc_setAssociatedObject(delegate, kForwardedOutputStateKey,
                                 (__bridge id)state,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        /* 内存不会泄漏 —— associated object 在 delegate 释放时自动释放；
         * 但 calloc 的内存需要手动 free。用 dealloc swizzle 或者直接在
         * VCamReplacementController 里统一管理更安全。这里简化处理。*/
    }
    return state;
}

/* ============================================================
 * didOutput 替换实现 —— 抄 VCamForwardedVideoDelegate
 * ============================================================ */
static void lzkj_forwarded_didOutput(id self, SEL _cmd,
                                      AVCaptureOutput *output,
                                      CMSampleBufferRef sampleBuffer,
                                      AVCaptureConnection *connection) {

    /* 1. 从 associated object 拿原始 IMP */
    ForwardedOutputState *state = (ForwardedOutputState *)objc_getAssociatedObject(self, kForwardedOutputStateKey);
    if (!state || !state->originalDidOutputIMP) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v18] ⚠️ 没找到原始 IMP，直接返回");
        return;
    }

    /* 2. 查缓冲 */
    CVPixelBufferRef usbPx = (CVPixelBufferRef)vcam_buffer_pop_latest(NULL);

    if (usbPx && state->replacementEnabled) {
        /* 3. 构造新 CMSampleBuffer */
        CMVideoFormatDescriptionRef fmt = NULL;
        CMSampleBufferRef newSB = NULL;

        if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, usbPx, &fmt) == noErr && fmt) {
            CMSampleTimingInfo timing = {
                .duration = CMTimeMake(1, 30),
                .presentationTimeStamp = sampleBuffer ? CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                                                      : CMClockGetTime(CMClockGetHostTimeClock()),
                .decodeTimeStamp = kCMTimeInvalid,
            };
            if (CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, usbPx, true, NULL, NULL, fmt, &timing, &newSB) == noErr && newSB) {
                /* 4. 调原始 IMP，传入 USB 帧 */
                ((void (*)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *))
                 state->originalDidOutputIMP)(self, _cmd, output, newSB, connection);

                CFRelease(newSB);
                CFRelease(fmt);
                CVBufferRelease(usbPx);

                g_replaced++;
                if ((g_replaced & 0x3F) == 1) {
                    os_log(OS_LOG_DEFAULT, "[lzkj][v18] ✅ 已注入 USB 帧 x%ld (cls=%{public}s)",
                           g_replaced, class_getName(object_getClass(self)));
                }
                return;
            }
            CFRelease(fmt);
        }
        CVBufferRelease(usbPx);
    }

    /* 5. 透传原始系统帧 */
    g_passthrough++;
    if ((g_passthrough & 0x3F) == 1) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v18] didOutput 透传 x%ld (缓冲空)", g_passthrough);
    }

    ((void (*)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *))
     state->originalDidOutputIMP)(self, _cmd, output, sampleBuffer, connection);
}

/* ============================================================
 * hookCaptureDelegate: —— 抄四海这个方法名和逻辑
 * ============================================================ */
static void hookCaptureDelegate(id delegate) {
    if (!delegate) return;

    Class cls = object_getClass(delegate);
    SEL didOutputSel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
    Method m = class_getInstanceMethod(cls, didOutputSel);

    if (!m) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v18] ⚠️ %{public}s 没实现 didOutput，跳过", class_getName(cls));
        return;
    }

    /* 防重复：检查 associated object 里有没有已经存了 IMP */
    ForwardedOutputState *exist = (ForwardedOutputState *)objc_getAssociatedObject(delegate, kForwardedOutputStateKey);
    if (exist && exist->originalDidOutputIMP) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v18] %{public}s 已经 hook 过了，跳过", class_getName(cls));
        return;
    }

    /* 创建/拿到 state */
    ForwardedOutputState *state = get_or_create_state(delegate);

    /* 1. 用 MSHookMessageEx —— 抄四海！它内部遍历所有子类（解决 KVO）*/
    IMP oldIMP = NULL;
    BOOL ok = MSHookMessageEx(cls, didOutputSel, (IMP)lzkj_forwarded_didOutput, &oldIMP);

    os_log(OS_LOG_DEFAULT, "[lzkj][v18] 🎯 MSHookMessageEx(%{public}s, didOutput) ok=%d oldIMP=%p",
           class_getName(cls), ok, oldIMP);

    if (ok && oldIMP) {
        state->originalDidOutputIMP = oldIMP;
        os_log(OS_LOG_DEFAULT, "[lzkj][v18] ✅ %{public}s hook 完毕！已存原始 IMP", class_getName(cls));
    } else {
        os_log(OS_LOG_DEFAULT, "[lzkj][v18] ❌ MSHookMessageEx 失败！");
    }
}

/* ============================================================
 * collectOutputsFromSession: —— 抄四海这个方法
 * ============================================================ */
static void collectOutputsFromSession(AVCaptureSession *session) {
    if (!session) return;

    NSArray *outputs = session.outputs;
    os_log(OS_LOG_DEFAULT, "[lzkj][v18] 🔍 session.outputs.count = %lu", (unsigned long)outputs.count);

    for (AVCaptureOutput *out in outputs) {
        if ([out isKindOfClass:[AVCaptureVideoDataOutput class]]) {
            AVCaptureVideoDataOutput *vdo = (AVCaptureVideoDataOutput *)out;
            id delegate = vdo.sampleBufferDelegate;
            os_log(OS_LOG_DEFAULT, "[lzkj][v18]   📹 VideoDataOutput.delegate = %{public}s",
                   delegate ? class_getName([delegate class]) : "nil");
            if (delegate) {
                hookCaptureDelegate(delegate);
            }
        }
    }
}

/* ============================================================
 * hook setSampleBufferDelegate:queue:
 * 抄四海的时机：设 delegate 时立刻 hook
 * ============================================================ */
static IMP g_orig_setDelegateQ = NULL;

static void lzkj_setDelegateQ(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    os_log(OS_LOG_DEFAULT, "[lzkj][v18] 🎯 setSampleBufferDelegate:queue: delegate=%{public}s",
           delegate ? class_getName([delegate class]) : "nil");

    /* 调原始方法 */
    if (g_orig_setDelegateQ) {
        ((void (*)(id, SEL, id, dispatch_queue_t))g_orig_setDelegateQ)(self, _cmd, delegate, queue);
    }

    /* hook！ */
    if (delegate) {
        hookCaptureDelegate(delegate);
    }
}

/* ============================================================
 * AVCaptureSessionDidStartRunningNotification 回调
 * 抄四海：session 启动后主动扫所有 session.outputs
 * ============================================================ */
static void onSessionDidStartRunning(NSNotification *note) {
    AVCaptureSession *session = note.object;
    os_log(OS_LOG_DEFAULT, "[lzkj][v18] 📣 收到 AVCaptureSessionDidStartRunning！");
    collectOutputsFromSession(session);
}

/* ============================================================
 * installHookIfNeeded —— 抄四海的单例防重入模式
 * ============================================================ */
static void installHookIfNeeded(void) {
    if (g_hooks_installed) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v18] installHookIfNeeded: 已安装过，跳过");
        return;
    }
    g_hooks_installed = YES;

    os_log(OS_LOG_DEFAULT, "[lzkj][v18] ===== VCamReplacementController.installHookIfNeeded =====");

    /* 1. hook setSampleBufferDelegate:queue: —— 用 MSHookMessageEx！*/
    Class vdo = NSClassFromString(@"AVCaptureVideoDataOutput");
    if (vdo) {
        SEL sel = @selector(setSampleBufferDelegate:queue:);
        MSHookMessageEx(vdo, sel, (IMP)lzkj_setDelegateQ, (IMP *)&g_orig_setDelegateQ);
        os_log(OS_LOG_DEFAULT, "[lzkj][v18] ✅ MSHookMessageEx(AVCaptureVideoDataOutput, setSampleBufferDelegate:queue:) → orig=%p", g_orig_setDelegateQ);
    }

    /* 2. 监听 AVCaptureSessionDidStartRunningNotification —— 抄四海！*/
    [[NSNotificationCenter defaultCenter] addObserverForName:AVCaptureSessionDidStartRunningNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
                                                      onSessionDidStartRunning(note);
                                                  }];
    os_log(OS_LOG_DEFAULT, "[lzkj][v18] ✅ 已监听 AVCaptureSessionDidStartRunningNotification");

    /* 3. 延迟 8 秒后主动扫 IESMMCaptureKit 的所有实例（兜底）*/
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        os_log(OS_LOG_DEFAULT, "[lzkj][v18] 🔔 延迟8s：主动扫 session.outputs + IESMMCaptureKit");

        /* 找所有 AVCaptureSession 实例 */
        /* 简单做法：扫 IESMMCaptureKit */
        Class iesmm = NSClassFromString(@"IESMMCaptureKit");
        if (iesmm) {
            hookCaptureDelegate([[iesmm alloc] init]); /* 实例不重要，hook 的是类 + 所有子类 */
            /* 但实际上我们 hook 的是 delegate 对象的类... MSHookMessageEx 会遍历所有子类 */
        }
    });

    os_log(OS_LOG_DEFAULT, "[lzkj][v18] ===== 安装完毕 =====");
}

/* ============================================================
 * 外部入口 —— 抄四海的 LoadControl.dylib 调我们的方式
 * ============================================================ */
void lzkj_hook_install(void) {
    installHookIfNeeded();
}
