/*
 * rtc_hook.m —— v17 最终版！
 *
 * v16 失败根因：抖音用 KVO，Runtime 自动生成 NSKVONotifying_IESMMCaptureKit 子类
 *              我们 hook 了原始类的方法表，但实际 delegate 是 KVO 子类对象！
 *              Runtime 优先查子类方法表 → 没被替换 → 调到原始实现！
 *
 * 四海方案用 libhooker 的 MSHookMessageEx 直接 hook IMP，
 * 但我们不能引入 300KB 的 substrate，所以：
 *
 * v17 策略：
 *   1. hook setSampleBufferDelegate:queue: 时机不变
 *   2. hook delegate 类 + 它的所有子类（包括 KVO 自动生成的）
 *   3. 用 method_setImplementation 逐个替换每个类的 didOutput
 *   4. 每个类单独存原始 IMP
 */

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>

#include <os/log.h>
#include "vcam_buffer.h"

static long g_replaced = 0;
static long g_passthrough = 0;

/* 类名 → 原始 IMP（每个类单独存） */
static NSMutableDictionary *g_origMap = nil;

/* ============================================================
 * 我们的 didOutput 实现（全局唯一，所有类共用）
 * ============================================================ */
static void lzkj_didOutput(id self, SEL _cmd,
                           AVCaptureOutput *output,
                           CMSampleBufferRef sampleBuffer,
                           AVCaptureConnection *connection) {

    /* 关键：用子类名查 IMP！因为 self 可能是 KVO 子类 */
    Class cls = object_getClass(self);
    NSString *key = NSStringFromClass(cls);
    NSValue *val = g_origMap[key];
    IMP origIMP = val ? (IMP)[val pointerValue] : NULL;

    if (!origIMP) {
        /* fallback：遍历字典找父类 IMP */
        for (NSString *k in g_origMap) {
            Class cand = NSClassFromString(k);
            if (cand && [self isKindOfClass:cand]) {
                origIMP = (IMP)[g_origMap[k] pointerValue];
                if (origIMP) {
                    os_log(OS_LOG_DEFAULT, "[lzkj][v17] fallback 用父类 %{public}s 的 IMP", k.UTF8String);
                    break;
                }
            }
        }
    }

    if (!origIMP) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v17] ⚠️ 完全找不到 IMP！cls=%{public}s", class_getName(cls));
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
                    os_log(OS_LOG_DEFAULT, "[lzkj][v17] ✅ 已注入 USB 帧 x%ld (cls=%{public}s)",
                           g_replaced, class_getName(cls));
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
        os_log(OS_LOG_DEFAULT, "[lzkj][v17] didOutput 透传 x%ld (缓冲空, cls=%{public}s)",
               g_passthrough, class_getName(cls));
    }

    ((void (*)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *))
     origIMP)(self, _cmd, output, sampleBuffer, connection);
}

/* ============================================================
 * hook 单个类的 didOutput
 * ============================================================ */
static BOOL hook_single_class(Class cls) {
    if (!cls) return NO;

    SEL didOutputSel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
    Method m = class_getInstanceMethod(cls, didOutputSel);
    if (!m) return NO;

    NSString *key = NSStringFromClass(cls);
    if (g_origMap[key]) {
        /* 已经 hook 过了 */
        return YES;
    }

    IMP origIMP = method_getImplementation(m);
    const char *types = method_getTypeEncoding(m);

    /* method_setImplementation 直接改 IMP！不管子类父类，这个类的方法表被改了 */
    IMP oldIMP = method_setImplementation(m, (IMP)lzkj_didOutput);

    if (!g_origMap) g_origMap = [NSMutableDictionary new];
    g_origMap[key] = [NSValue valueWithPointer:origIMP];

    os_log(OS_LOG_DEFAULT, "[lzkj][v17] 🔧 hook %{public}s  orig=%p → new=%p (old返回=%p)",
           class_getName(cls), origIMP, (IMP)lzkj_didOutput, oldIMP);

    return YES;
}

/* ============================================================
 * hook 类 + 所有子类（包括 KVO 自动生成的 NSKVONotifying_*）
 * ============================================================ */
static void hook_class_and_all_subclasses(Class baseCls) {
    if (!baseCls) return;

    os_log(OS_LOG_DEFAULT, "[lzkj][v17] 🎯 开始 hook %{public}s + 所有子类", class_getName(baseCls));

    /* 1. 先 hook 基类本身 */
    hook_single_class(baseCls);

    /* 2. 遍历所有已注册的类，找 baseCls 的子类 */
    int classCount = objc_getClassList(NULL, 0);
    Class *allClasses = (Class *)malloc(sizeof(Class) * classCount);
    classCount = objc_getClassList(allClasses, classCount);

    int hooked = 0;
    for (int i = 0; i < classCount; i++) {
        Class cls = allClasses[i];
        /* 是 baseCls 的子类吗？（包括 KVO 子类 NSKVONotifying_IESMMCaptureKit）*/
        if (cls != baseCls && [cls isSubclassOfClass:baseCls]) {
            if (hook_single_class(cls)) hooked++;
        }
    }

    free(allClasses);

    os_log(OS_LOG_DEFAULT, "[lzkj][v17] ✅ hook 完毕：基类+%d 个子类 (共 %lu 条记录)",
           hooked, (unsigned long)g_origMap.count);

    /* 打印所有被 hook 的类名 */
    for (NSString *k in g_origMap) {
        os_log(OS_LOG_DEFAULT, "[lzkj][v17]   📌 已 hook: %{public}s", k.UTF8String);
    }
}

/* ============================================================
 * hook setSampleBufferDelegate:queue:
 * ============================================================ */
static IMP g_orig_setDelegateQ = NULL;

static void lzkj_setDelegateQ(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    os_log(OS_LOG_DEFAULT, "[lzkj][v17] 🎯 setSampleBufferDelegate:queue: delegate=%{public}s",
           delegate ? class_getName([delegate class]) : "nil");

    /* 先调原始方法 */
    if (g_orig_setDelegateQ) {
        ((void (*)(id, SEL, id, dispatch_queue_t))g_orig_setDelegateQ)(
            self, _cmd, delegate, queue);
    }

    /* hook！关键：hook class_getSuperclass 的链上所有类！*/
    if (delegate) {
        Class cls = object_getClass(delegate);
        os_log(OS_LOG_DEFAULT, "[lzkj][v17]   delegate 实际类=%{public}s super=%{public}s",
               class_getName(cls), class_getName(class_getSuperclass(cls)));

        /* 方案1：直接 hook delegate 的实际类（不管是 KVO 子类还是原始类）*/
        hook_class_and_all_subclasses(cls);

        /* 方案2：同时也 hook 原始 IESMMCaptureKit 类（如果 delegate 是 KVO 子类）*/
        /* KVO 子类名格式：NSKVONotifying_IESMMCaptureKit */
        NSString *clsName = NSStringFromClass(cls);
        if ([clsName hasPrefix:@"NSKVONotifying_"]) {
            NSString *originalName = [clsName substringFromIndex:16]; /* 去掉 "NSKVONotifying_" */
            Class originalCls = NSClassFromString(originalName);
            if (originalCls && originalCls != cls) {
                os_log(OS_LOG_DEFAULT, "[lzkj][v17]   检测到 KVO 子类！同时 hook 原始类 %{public}s",
                       originalName.UTF8String);
                hook_single_class(originalCls);
            }
        }
    }
}

/* ============================================================
 * 安装
 * ============================================================ */
void lzkj_hook_install(void) {
    os_log(OS_LOG_DEFAULT, "[lzkj][v17] ===== 开始安装（KVO 子类全覆盖版）=====");

    /* 1. hook setSampleBufferDelegate:queue: */
    Class vdo = NSClassFromString(@"AVCaptureVideoDataOutput");
    if (vdo) {
        SEL sel = @selector(setSampleBufferDelegate:queue:);
        Method m = class_getInstanceMethod(vdo, sel);
        if (m) {
            g_orig_setDelegateQ = method_setImplementation(m, (IMP)lzkj_setDelegateQ);
            os_log(OS_LOG_DEFAULT, "[lzkj][v17] ✅ hook setSampleBufferDelegate:queue: → orig=%p", g_orig_setDelegateQ);
        }
    }

    /* 2. 初始化字典 */
    g_origMap = [NSMutableDictionary new];

    /* 3. 延迟 6 秒：等 KVO 子类生成后，主动扫一遍 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        Class iesmm = NSClassFromString(@"IESMMCaptureKit");
        if (iesmm) {
            os_log(OS_LOG_DEFAULT, "[lzkj][v17] 🔔 延迟6s后主动 hook IESMMCaptureKit 全部子类");
            hook_class_and_all_subclasses(iesmm);
        }
    });

    os_log(OS_LOG_DEFAULT, "[lzkj][v17] ===== 安装完毕 =====");
}
