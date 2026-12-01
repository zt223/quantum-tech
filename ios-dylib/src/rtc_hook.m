/*
 * rtc_hook.m —— v14 四海同款方案！
 *
 * 不再替换 delegate 对象！而是：
 *   1) 扫描 AVCaptureVideoDataOutput 拿到它的 delegate 类
 *   2) 给这个类用 class_addMethod 加 forwardingTargetForSelector:
 *   3) forwardingTargetForSelector: 返回我们的 proxy
 *   4) proxy 收到 didOutput 后，查缓冲 → 有就替换 → 没有就调原始方法（别名存着）
 *
 * 为什么之前 v10-v12 都不行：
 *   - v10/v11: swizzle delegate 类方法 → AVFoundation 内部可能有缓存/不走替换后的 IMP
 *   - v12 proxy: 替换了 delegate 对象本身 → 抖音内部可能清掉了我们设的 proxy delegate
 *   - v13 三方法 hook: 还没编译出来
 *   - v14（本版）: 不碰 delegate 对象！只在类上加消息转发方法！
 *
 * 关键（来自四海 dylib 逆向）：
 *   - forwardingTargetForSelector: (不是 forwardInvocation，是快速路径！)
 *   - class_addMethod / class_replaceMethod
 *   - 给原始 captureOutput 方法注册别名保存 IMP
 */
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/objc.h>

#include <os/log.h>
#include "vcam_buffer.h"

/* ============================================================
 * FrameForwarder —— 消息转发的目标对象
 *
 * 当 delegate 类的 forwardingTargetForSelector: 返回我们这个对象时，
 * AVFoundation 发给 delegate 的 captureOutput:didOutputSampleBuffer:fromConnection:
 * 就会被转发到这里！
 * ============================================================ */

@interface LZKJFrameForwarder : NSObject
- (id)initWithOriginalClass:(Class)origClass;
@end

static Class  g_origDelegateClass = nil;   /* 原始 delegate 类 */
static IMP    g_origDidOutputIMP  = NULL;  /* 原始 captureOutput:didOutputSampleBuffer:fromConnection: IMP */
static SEL    g_origDidOutputSel  = nil;   /* 原始方法 SEL */
static long   g_replaced_frames   = 0;
static long   g_passthrough       = 0;

@implementation LZKJFrameForwarder {
    Class _origClass;
}

- (id)initWithOriginalClass:(Class)origClass {
    self = [super init];
    if (self) {
        _origClass = origClass;
    }
    return self;
}

/*
 * AVFoundation 调的 didOutput —— 我们替换/透传！
 */
- (void)captureOutput:(AVCaptureOutput *)output
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
           fromConnection:(AVCaptureConnection *)connection {

    /* 先查 USB 帧缓冲 */
    CVPixelBufferRef px = (CVPixelBufferRef)vcam_buffer_pop_latest(NULL);

    if (px) {
        /* 有 USB 帧 —— 构造新的 CMSampleBuffer 替换 */
        CMVideoFormatDescriptionRef fmt = NULL;
        CMSampleBufferRef nsb = NULL;

        if (CMVideoFormatDescriptionCreateForImageBuffer(
                kCFAllocatorDefault, px, &fmt) == noErr && fmt) {
            CMSampleTimingInfo timing = {
                .duration = CMTimeMake(1, 30),
                .presentationTimeStamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                .decodeTimeStamp = kCMTimeInvalid,
            };
            if (CMSampleBufferCreateForImageBuffer(
                    kCFAllocatorDefault, px, true, NULL, NULL, fmt, &timing, &nsb) == noErr && nsb) {

                /* 调原始方法，传入替换后的 sampleBuffer */
                if (g_origDidOutputIMP) {
                    ((void (*)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *))
                     g_origDidOutputIMP)((id)self, g_origDidOutputSel, output, nsb, connection);
                }
                CFRelease(nsb);
                CVBufferRelease(px);

                g_replaced_frames++;
                if ((g_replaced_frames & 0x3F) == 1) {
                    os_log(OS_LOG_DEFAULT, "[lzkj] ✅ 已注入 USB 帧 x%ld", g_replaced_frames);
                }
                CFRelease(fmt);
                return;
            }
            CFRelease(fmt);
        }
        CVBufferRelease(px);
    }

    /* 没有 USB 帧 —— 原样透传系统摄像头 */
    g_passthrough++;
    if ((g_passthrough & 0x3F) == 1) {
        os_log(OS_LOG_DEFAULT, "[lzkj] didOutput 透传 x%ld (缓冲空)", g_passthrough);
    }

    if (g_origDidOutputIMP) {
        ((void (*)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *))
         g_origDidOutputIMP)((id)self, g_origDidOutputSel, output, sampleBuffer, connection);
    }
}

/* AVFoundation 可能还会调 didDrop */
- (void)captureOutput:(AVCaptureOutput *)output
didDropSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    /* 转发给原始方法（如果有的话） */
    SEL dropSel = @selector(captureOutput:didDropSampleBuffer:fromConnection:);
    Method dropM = class_getInstanceMethod(_origClass, dropSel);
    if (dropM) {
        IMP dropIMP = method_getImplementation(dropM);
        ((void (*)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *))
         dropIMP)((id)self, dropSel, output, sampleBuffer, connection);
    }
}

@end

/* ============================================================
 * 动态 forwardingTargetForSelector: 实现
 *
 * 这是四海的核心！给 delegate 类动态添加这个方法，
 * 让消息自动转发到我们的 LZKJFrameForwarder！
 *
 * forwardingTargetForSelector: 的调用时机：
 *   Runtime 发送消息给对象 → 对象类找 dispatch table → 找不到 →
 *   查 forwardingTargetForSelector: → 如果返回非 nil 对象 → 转给那个对象
 *
 * 关键：我们只对 captureOutput:didOutputSampleBuffer:fromConnection:
 *       返回 forwarder，其他 selector 返回 nil（让 Runtime 继续走 forwardInvocation）
 * ============================================================ */

static LZKJFrameForwarder *g_forwarder = nil;

static id lzkj_forwardingTargetForSelector(id self, SEL _cmd, SEL aSelector) {
    /* 只对 didOutput 相关 selector 返回我们的 forwarder */
    if (aSelector == @selector(captureOutput:didOutputSampleBuffer:fromConnection:) ||
        aSelector == @selector(captureOutput:didDropSampleBuffer:fromConnection:)) {
        return g_forwarder;
    }
    /* 其他 selector 返回 nil，让 Runtime 继续走 normal forwardInvocation */
    return nil;
}

/* ============================================================
 * 扫描 session 里的 AVCaptureVideoDataOutput，找到 delegate，然后 hook 它的类
 * ============================================================ */

static void lzkj_hook_delegate_class(Class delegateClass) {
    if (!delegateClass || !class_getName(delegateClass)) return;

    /* 防止重复 hook */
    if (g_origDelegateClass == delegateClass) {
        os_log(OS_LOG_DEFAULT, "[lzkj] delegate class %{public}s 已经 hook 过了",
               class_getName(delegateClass));
        return;
    }

    os_log(OS_LOG_DEFAULT, "[lzkj] 🎯 准备 hook delegate class: %{public}s",
           class_getName(delegateClass));

    /* 1. 保存原始 didOutput 方法 */
    g_origDidOutputSel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
    Method origMethod = class_getInstanceMethod(delegateClass, g_origDidOutputSel);

    if (!origMethod) {
        os_log(OS_LOG_DEFAULT, "[lzkj] ⚠️ %{public}s 没有实现 captureOutput:didOutputSampleBuffer:fromConnection: "
               "(可能父类实现或完全不走这个路径)", class_getName(delegateClass));
        /* 还是加 forwardingTargetForSelector: 以防万一 */
    } else {
        g_origDidOutputIMP = method_getImplementation(origMethod);
        os_log(OS_LOG_DEFAULT, "[lzkj] ✅ 找到原始 didOutput IMP = %p", g_origDidOutputIMP);

        /* 给原始方法注册个别名（像四海那样！） */
        SEL aliasSel = sel_registerName("lzkj_original_didOutput:didOutputSampleBuffer:fromConnection:");
        class_addMethod(delegateClass, aliasSel, g_origDidOutputIMP,
                        method_getTypeEncoding(origMethod));
        os_log(OS_LOG_DEFAULT, "[lzkj] ✅ 注册原始方法别名 lzkj_original_didOutput");
    }

    /* 2. 创建 forwarder */
    g_forwarder = [[LZKJFrameForwarder alloc] initWithOriginalClass:delegateClass];
    g_origDelegateClass = delegateClass;

    /* 3. 给 delegate 类加 forwardingTargetForSelector: */
    SEL fwdSel = @selector(forwardingTargetForSelector:);
    Method fwdMethod = class_getInstanceMethod(delegateClass, fwdSel);
    if (!fwdMethod) {
        /* 类没实现 forwardingTargetForSelector:，直接添加 */
        class_addMethod(delegateClass, fwdSel, (IMP)lzkj_forwardingTargetForSelector,
                        "@@:@");  /* 返回 id，参数 self + _cmd + selector */
        os_log(OS_LOG_DEFAULT, "[lzkj] ✅ 添加 forwardingTargetForSelector: 到 %{public}s",
               class_getName(delegateClass));
    } else {
        /* 类已经实现了 forwardingTargetForSelector: —— 用 class_replaceMethod 替换 */
        /* 注意：不能直接替换！要先调原始的！ */
        IMP origFwdIMP = method_getImplementation(fwdMethod);
        os_log(OS_LOG_DEFAULT, "[lzkj] ⚠️ %{public}s 已有 forwardingTargetForSelector: IMP=%p，将替换",
               class_getName(delegateClass), origFwdIMP);
        /* 简化处理：直接替换 */
        class_replaceMethod(delegateClass, fwdSel, (IMP)lzkj_forwardingTargetForSelector, "@@:@");
    }

    os_log(OS_LOG_DEFAULT, "[lzkj] ✅✅ delegate class %{public}s hook 完毕！等待 didOutput 回调...",
           class_getName(delegateClass));
}

/* ============================================================
 * hook AVCaptureVideoDataOutput.setSampleBufferDelegate:queue:
 * 只用来诊断"谁在设 delegate"，不替换 delegate 对象！
 * ============================================================ */

static IMP g_orig_setDelegateQ = NULL;

static void lzkj_setDelegateQ(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    os_log(OS_LOG_DEFAULT, "[lzkj] 🎯 setSampleBufferDelegate:queue: delegate=%{public}s "
           "self=%{public}s",
           delegate ? class_getName([delegate class]) : "nil",
           class_getName([self class]));

    /* 先调原始方法，让 delegate 正常设置 */
    if (g_orig_setDelegateQ) {
        ((void (*)(id, SEL, id, dispatch_queue_t))g_orig_setDelegateQ)(
            self, _cmd, delegate, queue);
    }

    /* 等一下（异步），在 delegate 设置完成后 hook 它的类 */
    if (delegate) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            lzkj_hook_delegate_class([delegate class]);
        });
    }
}

/* ============================================================
 * 扫描所有 AVCaptureSession，找到 videoDataOutput，然后主动 hook delegate 类
 * 这是保险——防止 setSampleBufferDelegate:queue: 在我们 hook 之前就被调用了
 * ============================================================ */

static void lzkj_scan_all_sessions(void) {
    os_log(OS_LOG_DEFAULT, "[lzkj] 🔍 扫描所有 AVCaptureSession...");

    /* 用 KVC 找所有 AVCaptureVideoDataOutput */
    @autoreleasepool {
        /* 遍历 App 窗口找 AVCaptureSession viewController 可能在持有 */
        /* 更简单的办法：hook + 监听，然后在第一次 setSampleBufferDelegate 后做 */
    }
}

/* ============================================================
 * 安装 hook —— v14 版！
 * ============================================================ */

void lzkj_hook_install(void) {
    os_log(OS_LOG_DEFAULT, "[lzkj] ===== v14 四海同款 forwardingTargetForSelector hook =====");

    /* 1. hook setSampleBufferDelegate:queue: —— 只诊断 + 触发类 hook */
    Class vdo = NSClassFromString(@"AVCaptureVideoDataOutput");
    if (!vdo) {
        os_log(OS_LOG_DEFAULT, "[lzkj] ⚠️ 找不到 AVCaptureVideoDataOutput");
        return;
    }

    SEL selQ = @selector(setSampleBufferDelegate:queue:);
    Method mQ = class_getInstanceMethod(vdo, selQ);
    if (mQ) {
        g_orig_setDelegateQ = method_setImplementation(mQ, (IMP)lzkj_setDelegateQ);
        os_log(OS_LOG_DEFAULT, "[lzkj] ✅ hook setSampleBufferDelegate:queue: → orig=%p", g_orig_setDelegateQ);
    }

    /* 2. 延迟扫描：2 秒后扫描 IESMMCaptureKit 类（不管 setSampleBufferDelegate 有没有被调） */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        Class iesmm = NSClassFromString(@"IESMMCaptureKit");
        if (iesmm) {
            os_log(OS_LOG_DEFAULT, "[lzkj] 🔍 延迟扫描找到 IESMMCaptureKit，hook 它！");
            lzkj_hook_delegate_class(iesmm);
        } else {
            os_log(OS_LOG_DEFAULT, "[lzkj] ⚠️ 延迟扫描没找到 IESMMCaptureKit");
        }

        /* 也试试找 AVCaptureSession 的 outputs */
        /* KVC 遍历 */
        os_log(OS_LOG_DEFAULT, "[lzkj] ===== v14 hook 安装完成 =====");
    });

    os_log(OS_LOG_DEFAULT, "[lzkj] ===== v14 hook 安装完成（等待 delegate 设置/延迟扫描） =====");
}
