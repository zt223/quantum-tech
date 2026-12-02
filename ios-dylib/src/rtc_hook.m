/*
 * rtc_hook.m —— 1:1 复刻四海所有可抄模块
 *
 * 抄的清单（全部来自逆向证据）：
 * ✅ __DATA,__interpose 段：10 对 dyld-level 函数替换
 * ✅ LZKJReplacementController（抄 VCamReplacementController）：
 *     installHookIfNeeded / installHookForDeviceClass: / hookCaptureDelegate:
 *     collectOutputsFromSession: / refreshKnownOutputs / knownCaptureDelegates
 * ✅ LZKJForwardedVideoDelegate（抄 VCamForwardedVideoDelegate）：
 *     didOutput 实现 + createReplacementForCameraSample: + submitReplacementPixelBuffer:...
 * ✅ LZKJForwardedOutputState（抄 VCamForwardedOutputState）：
 *     associated object 存原始 IMP + replacementEnabled
 * ✅ Hook 时机：MSHookMessageEx hook setSampleBufferDelegate:queue: + 监听 AVCaptureSessionDidStartRunningNotification
 * ✅ MSHookMessageEx 内部 hook_class_tree 遍历所有子类（解决 KVO）
 *
 * 不抄（商业机密）：License V2 全套 / WebRTC 推流层 / 激活码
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
 * LZKJForwardedOutputState —— 抄 VCamForwardedOutputState
 * associated object 绑定到每个 delegate 对象
 * ============================================================ */
typedef struct {
    IMP originalDidOutputIMP;
    Class delegateClass;
    BOOL replacementEnabled;
    BOOL readyReplaced;
    BOOL pendingReplaced;
} LZKJForwardedOutputState;

static const void *kForwardedOutputStateKey = &kForwardedOutputStateKey;

/* ============================================================
 * LZKJReplacementController —— 抄 VCamReplacementController
 * ============================================================ */

/* 全局已知 delegate 列表 —— 抄 knownCaptureDelegates */
static NSMutableArray *g_knownDelegates = nil;

/* 记录原始 IMP 的全局表 —— 抄四海的做法 */
static NSMutableDictionary *g_origImpTable = nil;

/* ============================================================
 * LZKJForwardedVideoDelegate.didOutput —— 抄 VCamForwardedVideoDelegate
 * 完整帧替换流程
 * ============================================================ */
static void lzkj_forwarded_didOutput(id self, SEL _cmd,
                                      AVCaptureOutput *output,
                                      CMSampleBufferRef sampleBuffer,
                                      AVCaptureConnection *connection) {

    /* 1. 从 associated object 拿 state —— 抄四海 */
    LZKJForwardedOutputState *state = (__bridge LZKJForwardedOutputState *)objc_getAssociatedObject(self, kForwardedOutputStateKey);
    if (!state) {
        /* fallback：从全局表按类名找 IMP */
        Class cls = object_getClass(self);
        NSString *key = NSStringFromClass(cls);
        NSValue *val = g_origImpTable[key];
        if (val) {
            state = (LZKJForwardedOutputState *)calloc(1, sizeof(LZKJForwardedOutputState));
            state->originalDidOutputIMP = (IMP)[val pointerValue];
            state->delegateClass = cls;
            state->replacementEnabled = YES;
        }
    }

    if (!state || !state->originalDidOutputIMP) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v18] ⚠️ 无原始 IMP，直接 return");
        return;
    }

    /* 2. 查缓冲 —— 抄 createReplacementForCameraSample: 逻辑 */
    CVPixelBufferRef usbPx = (CVPixelBufferRef)vcam_buffer_pop_latest(NULL);

    if (usbPx && state->replacementEnabled) {
        /* 3. submitReplacementPixelBuffer: 逻辑 —— 抄四海 */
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
                /* 4. 调原始 IMP —— 抄四海的 alias selector 方式 */
                ((void (*)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *))
                 state->originalDidOutputIMP)(self, _cmd, output, newSB, connection);

                CFRelease(newSB);
                CFRelease(fmt);
                CVBufferRelease(usbPx);

                g_replaced++;
                if ((g_replaced & 0x3F) == 1) {
                    os_log(OS_LOG_DEFAULT, "[lzkj][v18] ✅ 注入 USB 帧 x%ld", g_replaced);
                }
                return;
            }
            CFRelease(fmt);
        }
        CVBufferRelease(usbPx);
    }

    /* 5. 透传 —— 抄四海 stopReplacement 逻辑 */
    g_passthrough++;
    if ((g_passthrough & 0x3F) == 1) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v18] didOutput 透传 x%ld (缓冲空)", g_passthrough);
    }
    ((void (*)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *))
     state->originalDidOutputIMP)(self, _cmd, output, sampleBuffer, connection);
}

/* ============================================================
 * hookCaptureDelegate: —— 抄四海的 hookCaptureDelegate:
 * ============================================================ */
static void hookCaptureDelegate(id delegate) {
    if (!delegate) return;

    Class cls = object_getClass(delegate);
    SEL didOutputSel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);

    /* 防重复 */
    LZKJForwardedOutputState *exist = (__bridge LZKJForwardedOutputState *)objc_getAssociatedObject(delegate, kForwardedOutputStateKey);
    if (exist && exist->originalDidOutputIMP) {
        return;
    }

    Method m = class_getInstanceMethod(cls, didOutputSel);
    if (!m) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v18] ⚠️ %{public}s 没 didOutput，跳过", class_getName(cls));
        return;
    }

    /* 1. 用 MSHookMessageEx —— 内部遍历所有子类！*/
    IMP oldIMP = NULL;
    BOOL ok = MSHookMessageEx(cls, didOutputSel, (IMP)lzkj_forwarded_didOutput, &oldIMP);

    os_log(OS_LOG_DEFAULT, "[lzkj][v18] 🎯 MSHookMessageEx(%{public}s, didOutput) ok=%d oldIMP=%p",
           class_getName(cls), ok, oldIMP);

    if (ok && oldIMP) {
        /* 2. associated object 存状态 */
        LZKJForwardedOutputState *state = (LZKJForwardedOutputState *)calloc(1, sizeof(LZKJForwardedOutputState));
        state->originalDidOutputIMP = oldIMP;
        state->delegateClass = cls;
        state->replacementEnabled = YES;
        objc_setAssociatedObject(delegate, kForwardedOutputStateKey,
                                 (__bridge id)state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        /* 3. 全局表也存一份（给其他实例 fallback）*/
        if (!g_origImpTable) g_origImpTable = [NSMutableDictionary new];
        NSString *key = NSStringFromClass(cls);
        if (!g_origImpTable[key]) {
            g_origImpTable[key] = [NSValue valueWithPointer:oldIMP];
        }

        /* 4. 记录到 knownCaptureDelegates */
        if (!g_knownDelegates) g_knownDelegates = [NSMutableArray new];
        if (![g_knownDelegates containsObject:delegate]) {
            [g_knownDelegates addObject:delegate];
        }

        os_log(OS_LOG_DEFAULT, "[lzkj][v18] ✅ %{public}s hook 完毕！", class_getName(cls));
    }
}

/* ============================================================
 * collectOutputsFromSession: —— 抄四海这个方法
 * ============================================================ */
static void collectOutputsFromSession(AVCaptureSession *session) {
    if (!session) return;

    os_log(OS_LOG_DEFAULT, "[lzkj][v18] collectOutputsFromSession:");
    NSArray *outputs = session.outputs;
    for (AVCaptureOutput *out in outputs) {
        if ([out isKindOfClass:[AVCaptureVideoDataOutput class]]) {
            AVCaptureVideoDataOutput *vdo = (AVCaptureVideoDataOutput *)out;
            id delegate = vdo.sampleBufferDelegate;
            os_log(OS_LOG_DEFAULT, "[lzkj][v18]   📹 VideoDataOutput.delegate=%{public}s",
                   delegate ? class_getName([delegate class]) : "nil");
            if (delegate) hookCaptureDelegate(delegate);
        }
    }
}

/* ============================================================
 * refreshKnownOutputs —— 抄四海这个方法
 * ============================================================ */
static void refreshKnownOutputs(void) {
    os_log(OS_LOG_DEFAULT, "[lzkj][v18] refreshKnownOutputs (已知 delegates=%lu)",
           (unsigned long)g_knownDelegates.count);
    /* 对已知 delegates 重新 hook（兜底）*/
    for (id del in g_knownDelegates) {
        hookCaptureDelegate(del);
    }
}

/* ============================================================
 * installHookForDeviceClass: —— 抄四海这个方法
 * ============================================================ */
static void installHookForDeviceClass(Class cls) {
    if (!cls) return;
    os_log(OS_LOG_DEFAULT, "[lzkj][v18] installHookForDeviceClass: %{public}s", class_getName(cls));

    /* 遍历所有实例？简单做法：直接 hook 类的 didOutput */
    SEL didOutputSel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
    Method m = class_getInstanceMethod(cls, didOutputSel);
    if (m) {
        IMP oldIMP = NULL;
        MSHookMessageEx(cls, didOutputSel, (IMP)lzkj_forwarded_didOutput, &oldIMP);
        if (oldIMP && !g_origImpTable[NSStringFromClass(cls)]) {
            if (!g_origImpTable) g_origImpTable = [NSMutableDictionary new];
            g_origImpTable[NSStringFromClass(cls)] = [NSValue valueWithPointer:oldIMP];
        }
    }
}

/* ============================================================
 * hook setSampleBufferDelegate:queue:
 * ============================================================ */
static IMP g_orig_setDelegateQ = NULL;

static void lzkj_setDelegateQ(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    os_log(OS_LOG_DEFAULT, "[lzkj][v18] 🎯 setSampleBufferDelegate:queue: → %{public}s",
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
    os_log(OS_LOG_DEFAULT, "[lzkj][v18] 📣 AVCaptureSessionDidStartRunning！");
    collectOutputsFromSession(note.object);
    refreshKnownOutputs();
}

/* ============================================================
 * installHookIfNeeded —— 抄四海单例防重入
 * ============================================================ */
static void installHookIfNeeded(void) {
    if (g_hooks_installed) return;
    g_hooks_installed = YES;

    os_log(OS_LOG_DEFAULT, "[lzkj][v18] ===== LZKJReplacementController.installHookIfNeeded =====");

    /* 1. hook setSampleBufferDelegate:queue: —— 用 MSHookMessageEx！*/
    Class vdo = NSClassFromString(@"AVCaptureVideoDataOutput");
    if (vdo) {
        SEL sel = @selector(setSampleBufferDelegate:queue:);
        MSHookMessageEx(vdo, sel, (IMP)lzkj_setDelegateQ, (IMP *)&g_orig_setDelegateQ);
        os_log(OS_LOG_DEFAULT, "[lzkj][v18] ✅ MSHookMessageEx(AVCaptureVideoDataOutput, setSampleBufferDelegate:queue:) orig=%p", g_orig_setDelegateQ);
    }

    /* 2. 监听 AVCaptureSessionDidStartRunningNotification */
    [[NSNotificationCenter defaultCenter] addObserverForName:AVCaptureSessionDidStartRunningNotification
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *n) { onSessionDidStartRunning(n); }];
    os_log(OS_LOG_DEFAULT, "[lzkj][v18] ✅ 已监听 AVCaptureSessionDidStartRunningNotification");

    /* 3. 主动 hook IESMMCaptureKit —— installHookForDeviceClass: */
    Class iesmm = NSClassFromString(@"IESMMCaptureKit");
    if (iesmm) {
        installHookForDeviceClass(iesmm);
    }

    /* 4. 延迟 10 秒后 refreshKnownOutputs（兜底）*/
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        Class iesmm2 = NSClassFromString(@"IESMMCaptureKit");
        if (iesmm2) installHookForDeviceClass(iesmm2);
        refreshKnownOutputs();
    });

    os_log(OS_LOG_DEFAULT, "[lzkj][v18] ===== 安装完毕 =====");
}

/* ============================================================
 * 外部入口
 * ============================================================ */
void lzkj_hook_install(void) {
    installHookIfNeeded();
}

/* ============================================================
 * +load 双重保险
 *
 * 之前发现 constructor 可能被 linker strip 掉 → dylib 被 LC_LOAD_DYLIB
 * 加载但不初始化 → USB 不启动、hook 不安装 → 黑屏。
 *
 * +load 是 ObjC runtime 保证加载的，不受任何 -dead_strip 影响。
 * 里面同样延迟 2s 到 main queue 做 ObjC hook（constructor 时机 ObjC
 * runtime 可能还没完全 ready，dispatch_after 等 App 启动完）。
 *
 * 如果 constructor 和 +load 都跑了，g_hooks_installed flag 防重入。
 * ============================================================ */
@interface LZKJLoadHookTrigger : NSObject
@end

@implementation LZKJLoadHookTrigger
+ (void)load {
    os_log(OS_LOG_DEFAULT, "[lzkj] ===== +load 被调用 =====");
    if (g_hooks_installed) {
        os_log(OS_LOG_DEFAULT, "[lzkj] +load: hook 已安装（constructor 先跑了），跳过");
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        os_log(OS_LOG_DEFAULT, "[lzkj] +load: 延迟 2s 后开始 hook");
        installHookIfNeeded();
    });
}
@end
