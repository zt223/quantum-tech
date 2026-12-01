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

static IMP  g_orig_setDelegate = NULL;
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
 * Hook setSampleBufferDelegate:queue:
 *
 * 只 hook 这一个方法！App 调这个方法设 delegate 时，
 * 我们把真实 delegate 包成 LZKJFrameProxy 再设回去。
 * ============================================================ */

static void lzkj_setDelegate(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    os_log(OS_LOG_DEFAULT, "[lzkj] 🎯 setSampleBufferDelegate 被调用! delegate=%{public}s",
           delegate ? class_getName([delegate class]) : "nil");

    /* 已经是我们的 proxy 了？直接调原始方法，不要双重包裹 */
    if ([delegate isKindOfClass:[LZKJFrameProxy class]]) {
        if (g_orig_setDelegate) {
            ((void (*)(id, SEL, id, dispatch_queue_t))g_orig_setDelegate)(
                self, _cmd, delegate, queue);
        }
        return;
    }

    /* 包一层 proxy */
    LZKJFrameProxy *proxy = [[LZKJFrameProxy alloc] initWithDelegate:delegate queue:queue];
    os_log(OS_LOG_DEFAULT, "[lzkj] 🔧 用 LZKJFrameProxy 包裹 %{public}s → 注入成功",
           delegate ? class_getName([delegate class]) : "nil");

    /* 调原始 setSampleBufferDelegate:queue:，传入 proxy */
    if (g_orig_setDelegate) {
        ((void (*)(id, SEL, id, dispatch_queue_t))g_orig_setDelegate)(
            self, _cmd, proxy, queue);
    }

    os_log(OS_LOG_DEFAULT, "[lzkj] ✅ Proxy 已设置，USB 帧注入随时生效");
}

/* ============================================================
 * 安装 hook —— 只改一个方法！
 * ============================================================ */

void lzkj_hook_install(void) {
    Class cls = NSClassFromString(@"AVCaptureVideoDataOutput");
    if (!cls) {
        os_log(OS_LOG_DEFAULT, "[lzkj] ⚠️ 找不到 AVCaptureVideoDataOutput");
        return;
    }

    SEL sel = NSSelectorFromString(@"setSampleBufferDelegate:queue:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        os_log(OS_LOG_DEFAULT, "[lzkj] ⚠️ 找不到 setSampleBufferDelegate:queue:");
        return;
    }

    g_orig_setDelegate = method_setImplementation(m, (IMP)lzkj_setDelegate);
    os_log(OS_LOG_DEFAULT, "[lzkj] ✅ v12 LZKJFrameProxy hook 已安装（proxy 模式，零 swizzling）");
}
