/*
 * rtc_hook.m —— 把摄像头采集替换成 USB 直连画面
 *
 * v11 策略（v10 hook 了 delegate 但 didOutput 没被触发！）：
 *   1) 同时 hook setSampleBufferDelegate:queue: + AVCaptureSession.startRunning
 *   2) 在 startRunning 瞬间扫描所有 session.outputs，强制 hook 所有 videoDataOutput
 *      的现有 delegate（不管抖音内部什么时候设置的）
 *   3) 每个 delegate 用 NSValue associated object 绑定自己的原始 IMP
 *
 * 原理：抖音 IESMMCaptureKit 可能在我们 hook setDelegate 之前就设好了 delegate，
 * 或者 startRunning 后内部做了某些操作。我们在 startRunning 这一刻强制接管，
 * 这是 AVFoundation 采集真正启动的最后时机。
 */
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/objc.h>

#include <os/log.h>
#include "vcam_buffer.h"
#include <stdio.h>

/* associated object keys */
static const char *kOrigDidOutputKey    = "lzkj.origDidOutput";
static const char *kOrigStartRunningKey = "lzkj.origStartRunning";

static IMP  g_orig_setDelegate = NULL;
static long g_replaced_frames  = 0;
static long g_passthrough      = 0;

typedef void (*DidOutputIMP)(id, SEL, id, CMSampleBufferRef, id);

void lzkj_hook_install(void);

/* ==================== 我们的 didOutput 实现 ==================== */

static void lzkj_didOutput(id self, SEL _cmd, id output,
                           CMSampleBufferRef sbuf, id connection) {
    NSValue *v = objc_getAssociatedObject(self, kOrigDidOutputKey);
    DidOutputIMP orig = v ? (DidOutputIMP)[v pointerValue] : NULL;
    if (!orig) {
        os_log(OS_LOG_DEFAULT, "[lzkj] ⚠️ delegate 无绑定原始 IMP，跳过");
        return;
    }

    CVPixelBufferRef px = (CVPixelBufferRef)vcam_buffer_pop_latest(NULL);

    if (px) {
        CMVideoFormatDescriptionRef fmt = NULL;
        if (CMVideoFormatDescriptionCreateForImageBuffer(
                kCFAllocatorDefault, px, &fmt) == noErr && fmt) {
            CMSampleTimingInfo timing = {
                .duration = CMTimeMake(1, 30),
                .presentationTimeStamp = sbuf ? CMSampleBufferGetPresentationTimeStamp(sbuf)
                                              : CMClockGetTime(CMClockGetHostTimeClock()),
                .decodeTimeStamp = kCMTimeInvalid,
            };
            CMSampleBufferRef nsb = NULL;
            OSStatus st = CMSampleBufferCreateForImageBuffer(
                kCFAllocatorDefault, px, true, NULL, NULL, fmt, &timing, &nsb);
            CFRelease(fmt);

            if (st == noErr && nsb) {
                orig(self, _cmd, output, nsb, connection);
                CFRelease(nsb);
                CVBufferRelease(px);
                if ((++g_replaced_frames & 0x3F) == 1) {
                    os_log(OS_LOG_DEFAULT, "[lzkj] ✅ 已注入 USB 帧 x%ld", g_replaced_frames);
                }
                return;
            }
        }
        CVBufferRelease(px);
    }

    /* 没有 USB 帧 —— 透传 */
    g_passthrough++;
    if ((g_passthrough & 0x3F) == 1) {
        os_log(OS_LOG_DEFAULT, "[lzkj] didOutput 透传 x%ld (缓冲空)", g_passthrough);
    }
    orig(self, _cmd, output, sbuf, connection);
}

/* ==================== hook 一个 delegate ==================== */

static void hook_delegate_class(id delegate) {
    if (!delegate) return;
    Class cls = object_getClass(delegate);
    if (!cls) return;

    SEL sel = NSSelectorFromString(@"captureOutput:didOutputSampleBuffer:fromConnection:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        /* 这个 delegate 不管视频，可能是 audio output 的 delegate */
        os_log(OS_LOG_DEFAULT, "[lzkj] delegate %{public}s 无 didOutput（可能不是视频输出）",
               class_getName(cls));
        return;
    }

    IMP current = method_getImplementation(m);
    if (current == (IMP)lzkj_didOutput) {
        NSValue *vb = objc_getAssociatedObject(delegate, kOrigDidOutputKey);
        if (vb && [vb pointerValue] != NULL) return;
    }

    const char *types = method_getTypeEncoding(m);
    IMP orig = method_getImplementation(m);

    if (class_addMethod(cls, sel, (IMP)lzkj_didOutput, types)) {
        /* 继承来的方法，直接 add */
    } else {
        /* 本类自己实现的，替换并保存原始 IMP */
        orig = method_setImplementation(m, (IMP)lzkj_didOutput);
    }

    NSValue *impValue = [NSValue valueWithPointer:(const void *)orig];
    objc_setAssociatedObject(delegate, kOrigDidOutputKey, impValue, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    os_log(OS_LOG_DEFAULT, "[lzkj] 🔧 已接管 delegate: %{public}s (orig IMP=%p)",
           class_getName(cls), orig);
}

/* ==================== 扫描 AVCaptureSession 的所有 outputs ==================== */

static void scan_session_outputs(AVCaptureSession *session) {
    if (!session) return;

    NSArray *outputs = [session outputs];
    os_log(OS_LOG_DEFAULT, "[lzkj] 📹 AVCaptureSession.outputs.count = %lu", (unsigned long)outputs.count);

    for (id output in outputs) {
        os_log(OS_LOG_DEFAULT, "[lzkj]   output: %{public}s", class_getName([output class]));

        if ([output isKindOfClass:[AVCaptureVideoDataOutput class]]) {
            AVCaptureVideoDataOutput *videoOut = (AVCaptureVideoDataOutput *)output;
            id delegate = [videoOut sampleBufferDelegate];
            os_log(OS_LOG_DEFAULT, "[lzkj]   videoDataOutput.delegate = %{public}s (delegate_ptr=%p)",
                   delegate ? class_getName([delegate class]) : "nil", delegate);
            hook_delegate_class(delegate);
        } else if ([output isKindOfClass:[AVCaptureAudioDataOutput class]]) {
            /* 音频输出也不管它，但打印一下 */
        }
    }
}

/* ==================== hook AVCaptureSession.startRunning ==================== */

static void lzkj_startRunning(id self, SEL _cmd) {
    /* 先扫描当前 outputs（delegate 可能在 startRunning 之前就设好了） */
    os_log(OS_LOG_DEFAULT, "[lzkj] 🎬 AVCaptureSession.startRunning 被调用！");
    scan_session_outputs(self);

    /* 先调原始 startRunning（从类上取，因为我们存到了 sessClass 上） */
    Class sessClass = NSClassFromString(@"AVCaptureSession");
    NSValue *v = objc_getAssociatedObject(sessClass, kOrigStartRunningKey);
    void (*origStart)(id, SEL) = v ? (void (*)(id, SEL))[v pointerValue] : NULL;
    if (origStart) {
        os_log(OS_LOG_DEFAULT, "[lzkj]   → 调原始 startRunning");
        origStart(self, _cmd);
    }

    /* startRunning 之后延迟再扫一遍 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
        os_log(OS_LOG_DEFAULT, "[lzkj] 🎬 startRunning 后再扫一遍 outputs");
        scan_session_outputs(self);
    });
}

/* ==================== hook setSampleBufferDelegate:queue: ==================== */

static void lzkj_setDelegate(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    os_log(OS_LOG_DEFAULT, "[lzkj] 🎯 setSampleBufferDelegate:queue: delegate=%{public}s",
           delegate ? class_getName([delegate class]) : "nil");
    hook_delegate_class(delegate);
    if (g_orig_setDelegate) {
        ((void (*)(id, SEL, id, dispatch_queue_t))g_orig_setDelegate)(
            self, _cmd, delegate, queue);
    }
}

/* ==================== 安装 ==================== */

void lzkj_hook_install(void) {
    /* 1) hook AVCaptureVideoDataOutput.setSampleBufferDelegate:queue: */
    Class vdoClass = NSClassFromString(@"AVCaptureVideoDataOutput");
    if (vdoClass) {
        SEL sel = NSSelectorFromString(@"setSampleBufferDelegate:queue:");
        Method m = class_getInstanceMethod(vdoClass, sel);
        if (m) {
            g_orig_setDelegate = method_setImplementation(m, (IMP)lzkj_setDelegate);
            os_log(OS_LOG_DEFAULT, "[lzkj] ✅ setSampleBufferDelegate hook 已安装");
        }
    }

    /* 2) hook AVCaptureSession.startRunning */
    Class sessClass = NSClassFromString(@"AVCaptureSession");
    if (sessClass) {
        SEL sel = NSSelectorFromString(@"startRunning");
        Method m = class_getInstanceMethod(sessClass, sel);
        if (m) {
            IMP orig = method_getImplementation(m);
            method_setImplementation(m, (IMP)lzkj_startRunning);
            NSValue *v = [NSValue valueWithPointer:(const void *)orig];
            /* 注意：不能用 objc_setAssociatedObject(self, ...) 因为 self 是实例变量
               而我们需要这个 IMP 在 hook 函数里访问到。用一个全局 + associated object
               存到一个 taget class 上 */
            objc_setAssociatedObject(sessClass, kOrigStartRunningKey, v, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            os_log(OS_LOG_DEFAULT, "[lzkj] ✅ AVCaptureSession.startRunning hook 已安装 (orig=%p)", orig);
        } else {
            os_log(OS_LOG_DEFAULT, "[lzkj] ⚠️ 找不到 startRunning 方法");
        }
    } else {
        os_log(OS_LOG_DEFAULT, "[lzkj] ⚠️ 找不到 AVCaptureSession 类");
    }

    os_log(OS_LOG_DEFAULT, "[lzkj] 🛠️ hook 安装完毕");
}
