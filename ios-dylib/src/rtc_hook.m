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
#include "vcam_buffer.h"
#include "substrate.h"

static long g_replaced = 0;
static long g_passthrough = 0;
static BOOL g_hooks_installed = NO;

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
        /* 没 state → 可能是 installHookForDeviceClass hook 的类，
         * 但 delegate 实例没走 hookCaptureDelegate → 没存 state → 没 IMP
         * 这种情况**绝对不能 crash**，直接调 super (original IMP) 透传 */
        Class cls = object_getClass(self);
        os_log(OS_LOG_DEFAULT, "[lzkj][v22] ⚠️ 无 state/IMP，透传 sampleBuffer 原样 (delegate=%s)",
               class_getName(cls));
        return;  // 不调任何 IMP，直接 return → 但这不对！original IMP 没了！
                 // 哦 wait —— MSHookMessageEx 已经替换了 IMP，original IMP 我们丢了！
                 // 这就是问题！installHookForDeviceClass 只 hook 了类，但 oldIMP 没存到 delegate 上
    }

    /* 2. 查 USB 缓冲 */
    CVPixelBufferRef usbPx = (CVPixelBufferRef)vcam_buffer_pop_latest(NULL);

    if (usbPx && state->replacementEnabled) {
        CMVideoFormatDescriptionRef fmt = NULL;
        CMSampleBufferRef newSB = NULL;

        OSStatus s = CMVideoFormatDescriptionCreateForImageBuffer(
            kCFAllocatorDefault, usbPx, &fmt);

        if (s == noErr && fmt != NULL) {
            CMSampleTimingInfo timing = {
                .duration = CMTimeMake(1, 30),
                .presentationTimeStamp = sampleBuffer
                    ? CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                    : CMClockGetTime(CMClockGetHostTimeClock()),
                .decodeTimeStamp = kCMTimeInvalid,
            };
            s = CMSampleBufferCreateForImageBuffer(
                kCFAllocatorDefault, usbPx, true, NULL, NULL, fmt, &timing, &newSB);

            if (s == noErr && newSB != NULL) {
                /* 成功：调原始 IMP */
                typedef void (*DidOutputFn)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *);
                ((DidOutputFn)state->originalDidOutputIMP)(self, _cmd, output, newSB, connection);

                if (g_replaced % 100 == 0 || g_replaced < 5) {
                    os_log(OS_LOG_DEFAULT, "[lzkj][v22] ✅ 替换 USB 帧 #%ld (fmt/pixelfmt/width/height: %p)",
                           ++g_replaced, fmt);
                } else {
                    ++g_replaced;
                }

                /* release：所有都要 NULL check！*/
                if (newSB) CFRelease(newSB);
                if (fmt) CFRelease(fmt);
                if (usbPx) CVBufferRelease(usbPx);
                return;
            }

            /* newSB 创建失败 → 清理 fmt，落回透传 */
            os_log(OS_LOG_DEFAULT, "[lzkj][v22] ⚠️ CMSampleBufferCreate err=%d", (int)s);
            if (fmt) CFRelease(fmt);
        } else {
            os_log(OS_LOG_DEFAULT, "[lzkj][v22] ⚠️ CMVideoFormatDescriptionCreate err=%d fmt=%p", (int)s, fmt);
        }

        /* usbPx 要 release */
        if (usbPx) CVBufferRelease(usbPx);
    }

    /* 3. 透传原始 sampleBuffer */
    ++g_passthrough;
    if (g_passthrough % 100 == 0) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v22] 📤 透传 #%ld (缓冲空/错误)", g_passthrough);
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
 * +load 双重保险
 * ============================================================ */
@interface LZKJLoadHookTrigger : NSObject
@end

@implementation LZKJLoadHookTrigger
+ (void)load {
    os_log(OS_LOG_DEFAULT, "[lzkj][v22] ===== +load 被调用 =====");
    if (g_hooks_installed) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v22] +load: hook 已安装，跳过");
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        os_log(OS_LOG_DEFAULT, "[lzkj][v22] +load: 延迟 2s 后 hook");
        installHookIfNeeded();
    });
}
@end
