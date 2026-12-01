/*
 * rtc_hook.m —— 把摄像头采集替换成 USB 直连画面
 *
 * v12 代理对象方案（彻底抛弃 method swizzling delegate 类！）：
 *   1) 只 hook 一个点：AVCaptureVideoDataOutput.setSampleBufferDelegate:queue:
 *   2) App 设置 delegate 时，**不碰 delegate 类的任何方法**
 *   3) 直接把真实 delegate 包一层 LZKJFrameProxy，再把 proxy 设回去
 *   4) Proxy 的 didOutput 永远先查 USB 帧缓冲，有就替换、没有就透传
 *
 * 为什么 v10/v11 不稳：
 *   - v10: method_setImplementation 改 delegate 类方法 —— 但 AVFoundation 可能通过
 *          内部路径调用 delegate，不走替换后的 IMP
 *   - v11: 加了 startRunning hook —— 递归扫描 outputs 修改 delegate，时机不对导致闪退
 *
 * 本方案优点：
 *   - AVCaptureVideoDataOutput.sampleBufferDelegate 就是我们的 proxy
 *   - AVFoundation 调 proxy.didOutput → 100% 被我们接管
 *   - proxy 再转发给真实 delegate，保持抖音 IESMMCaptureKit 的完整处理链
 *   - 无需 runtime 操作任意类、无 associated object 管理、无闪退风险
 */
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/objc.h>

#include <os/log.h>
#include "vcam_buffer.h"
#include <stdio.h>

static IMP  g_orig_setDelegateQ = NULL;   /* setSampleBufferDelegate:queue: */
static IMP  g_orig_setDelegateNQ = NULL;  /* setSampleBufferDelegate: (no queue) */
static IMP  g_orig_setDelegateV = NULL;   /* setDelegate: (AVCaptureOutput) */
static long g_replaced_frames  = 0;
static long g_passthrough      = 0;

/* ============================================================
 * LZKJFrameProxy —— 把真实 delegate 包起来
 *
 * 必须实现 AVFoundation 代理协议方法：
 *   captureOutput:didOutputSampleBuffer:fromConnection:  (视频帧)
 *   captureOutput:didDropSampleBuffer:fromConnection:    (丢帧通知)
 *   captureOutput:didFinishProcessingPhoto:error:         (拍照)
 *   captureOutput:didFinishProcessingPhotoResolution:.... (拍照)
 *   captureOutput:didFinishRecordingLivePhotoMovie...    (Live Photo)
 * ============================================================ */

@interface LZKJFrameProxy : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate> {
    @public
    id __weak _realDelegate;     /* 真实 delegate（weak，避免 retain cycle） */
    dispatch_queue_t _realQueue;  /* 真实队列（delegate 设置时传入的） */
}
@end

@implementation LZKJFrameProxy

- (id)initWithDelegate:(id)delegate queue:(dispatch_queue_t)queue {
    self = [super init];
    if (self) {
        _realDelegate = delegate;
        _realQueue = queue;
    }
    return self;
}

/* AVFoundation 调的 —— 视频帧回调（核心！） */
- (void)captureOutput:(AVCaptureOutput *)output
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
           fromConnection:(AVCaptureConnection *)connection {

    /* 先查 USB 帧缓冲 */
    CVPixelBufferRef px = (CVPixelBufferRef)vcam_buffer_pop_latest(NULL);

    if (px) {
        CMVideoFormatDescriptionRef fmt = NULL;
        if (CMVideoFormatDescriptionCreateForImageBuffer(
                kCFAllocatorDefault, px, &fmt) == noErr && fmt) {
            CMSampleTimingInfo timing = {
                .duration = CMTimeMake(1, 30),
                .presentationTimeStamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                .decodeTimeStamp = kCMTimeInvalid,
            };
            CMSampleBufferRef nsb = NULL;
            OSStatus st = CMSampleBufferCreateForImageBuffer(
                kCFAllocatorDefault, px, true, NULL, NULL, fmt, &timing, &nsb);
            CFRelease(fmt);

            if (st == noErr && nsb) {
                /* 转发给真实 delegate（如果有的话） */
                if (_realDelegate && [_realDelegate respondsToSelector:
                    @selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) {
                    [_realDelegate captureOutput:output
                            didOutputSampleBuffer:nsb
                                   fromConnection:connection];
                }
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

    /* 没有 USB 帧 —— 原样透传系统摄像头 */
    g_passthrough++;
    if ((g_passthrough & 0x3F) == 1) {
        os_log(OS_LOG_DEFAULT, "[lzkj] didOutput 透传 x%ld (缓冲空)", g_passthrough);
    }
    if (_realDelegate && [_realDelegate respondsToSelector:
        @selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) {
        [_realDelegate captureOutput:output
                didOutputSampleBuffer:sampleBuffer
                       fromConnection:connection];
    }
}

/* 丢帧通知 —— 也转发给真实 delegate（有的 App 会处理这个） */
- (void)captureOutput:(AVCaptureOutput *)output
didDropSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    if (_realDelegate && [_realDelegate respondsToSelector:
        @selector(captureOutput:didDropSampleBuffer:fromConnection:)]) {
        [_realDelegate captureOutput:output
                 didDropSampleBuffer:sampleBuffer
                        fromConnection:connection];
    }
}

/* 让 AVFoundation 认为我们是 videoDataOutputSampleBufferDelegate */
- (BOOL)respondsToSelector:(SEL)aSelector {
    /* 我们自己的 didOutput —— 永远 YES */
    if (aSelector == @selector(captureOutput:didOutputSampleBuffer:fromConnection:) ||
        aSelector == @selector(captureOutput:didDropSampleBuffer:fromConnection:)) {
        return YES;
    }
    /* 其他 —— 看真实 delegate 会不会响应 */
    if (_realDelegate && [_realDelegate respondsToSelector:aSelector]) {
        return YES;
    }
    return [super respondsToSelector:aSelector];
}

/* 让 forwardInvocation 处理真实 delegate 的其他回调（比如拍照） */
- (void)forwardInvocation:(NSInvocation *)anInvocation {
    if (_realDelegate && [_realDelegate respondsToSelector:[anInvocation selector]]) {
        [anInvocation invokeWithTarget:_realDelegate];
    }
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)aSelector {
    NSMethodSignature *sig = [super methodSignatureForSelector:aSelector];
    if (sig) return sig;
    if (_realDelegate) {
        return [(id)_realDelegate methodSignatureForSelector:aSelector];
    }
    return nil;
}

/* 打印真实 delegate 类型，方便诊断 */
- (NSString *)description {
    return [NSString stringWithFormat:@"LZKJFrameProxy wrapping: %@", _realDelegate];
}

@end

/* ============================================================
 * 统一的 proxy 安装逻辑
 * ============================================================ */
static id lzkj_wrap_delegate(id delegate) {
    if ([delegate isKindOfClass:[LZKJFrameProxy class]]) {
        return delegate; /* 已经包过了 */
    }
    LZKJFrameProxy *proxy = [[LZKJFrameProxy alloc] initWithDelegate:delegate queue:dispatch_get_main_queue()];
    os_log(OS_LOG_DEFAULT, "[lzkj] 🔧 用 LZKJFrameProxy 包裹 %{public}s → 注入成功",
           delegate ? class_getName([delegate class]) : "nil");
    return proxy;
}

/* ============================================================
 * Hook 1: setSampleBufferDelegate:queue: （AVCaptureVideoDataOutput 主要方法）
 * ============================================================ */
static void lzkj_setDelegateQ(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    os_log(OS_LOG_DEFAULT, "[lzkj] 🎯 setSampleBufferDelegate:queue: delegate=%{public}s",
           delegate ? class_getName([delegate class]) : "nil");

    if (g_orig_setDelegateQ) {
        id wrapped = lzkj_wrap_delegate(delegate);
        ((void (*)(id, SEL, id, dispatch_queue_t))g_orig_setDelegateQ)(
            self, _cmd, wrapped, queue);
    }
}

/* ============================================================
 * Hook 2: setSampleBufferDelegate: （不带 queue 的版本！）
 * ============================================================ */
static void lzkj_setDelegateNQ(id self, SEL _cmd, id delegate) {
    os_log(OS_LOG_DEFAULT, "[lzkj] 🎯 setSampleBufferDelegate: (无queue!) delegate=%{public}s",
           delegate ? class_getName([delegate class]) : "nil");

    if (g_orig_setDelegateNQ) {
        id wrapped = lzkj_wrap_delegate(delegate);
        ((void (*)(id, SEL, id))g_orig_setDelegateNQ)(self, _cmd, wrapped);
    }
}

/* ============================================================
 * Hook 3: setDelegate: （AVCaptureOutput 基类的方法！）
 * ============================================================ */
static void lzkj_setDelegateV(id self, SEL _cmd, id delegate) {
    os_log(OS_LOG_DEFAULT, "[lzkj] 🎯 setDelegate: (AVCaptureOutput基类!) delegate=%{public}s self=%{public}s",
           delegate ? class_getName([delegate class]) : "nil",
           class_getName([self class]));

    if (g_orig_setDelegateV) {
        id wrapped = lzkj_wrap_delegate(delegate);
        ((void (*)(id, SEL, id))g_orig_setDelegateV)(self, _cmd, wrapped);
    }
}

/* ============================================================
 * 安装 hook —— 三个方法全 hook！
 * ============================================================ */

static void _try_hook(Class cls, const char *sel_name, IMP new_impl, IMP *out_orig) {
    SEL sel = sel_registerName(sel_name);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        os_log(OS_LOG_DEFAULT, "[lzkj] ⚠️ %{public}s 找不到方法 %{public}s",
               class_getName(cls), sel_name);
        return;
    }
    *out_orig = method_setImplementation(m, new_impl);
    os_log(OS_LOG_DEFAULT, "[lzkj] ✅ hook %{public}s.%{public}s → orig=%p",
           class_getName(cls), sel_name, *out_orig);
}

void lzkj_hook_install(void) {
    os_log(OS_LOG_DEFAULT, "[lzkj] ===== v13 三方法 hook 安装 =====");

    /* 1. AVCaptureVideoDataOutput 两个 setSampleBufferDelegate */
    Class vdo = NSClassFromString(@"AVCaptureVideoDataOutput");
    if (vdo) {
        _try_hook(vdo, "setSampleBufferDelegate:queue:",
                  (IMP)lzkj_setDelegateQ, &g_orig_setDelegateQ);
        _try_hook(vdo, "setSampleBufferDelegate:",
                  (IMP)lzkj_setDelegateNQ, &g_orig_setDelegateNQ);
    }

    /* 2. AVCaptureOutput 基类的 setDelegate: */
    Class co = NSClassFromString(@"AVCaptureOutput");
    if (co) {
        _try_hook(co, "setDelegate:", (IMP)lzkj_setDelegateV, &g_orig_setDelegateV);
    }

    /* 3. 额外：直接 swizzle IESMMCaptureKit 类的 captureOutput 方法！
     * 这是四海 dylib 里的做法！直接替换 delegate 类的 didOutput IMP
     * 用 class_replaceMethod + 改名存原始方法
     */
    Class iesmm = NSClassFromString(@"IESMMCaptureKit");
    if (iesmm) {
        SEL orig_sel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
        Method orig_m = class_getInstanceMethod(iesmm, orig_sel);
        if (orig_m) {
            /* 给原始方法改个别名存起来 */
            SEL alias_sel = sel_registerName("lzkj_original_didOutput:didOutputSampleBuffer:fromConnection:");
            class_addMethod(iesmm, alias_sel, method_getImplementation(orig_m),
                            method_getTypeEncoding(orig_m));
            /* 注意：这里我们不替换，只是先存一个别名，确认方法存在 */
            os_log(OS_LOG_DEFAULT, "[lzkj] ✅ IESMMCaptureKit.didOutput 方法存在，已注册别名");
        } else {
            os_log(OS_LOG_DEFAULT, "[lzkj] ⚠️ IESMMCaptureKit 没实现 didOutput（可能父类实现）");
        }
    }

    os_log(OS_LOG_DEFAULT, "[lzkj] ===== v13 hook 安装完成 =====");
}
