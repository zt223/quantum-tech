/*
 * rtc_hook.m —— 把摄像头采集替换成 USB 直连画面
 *
 * 原理（纯 objc runtime，不依赖 CydiaSubstrate）：
 *   1) dylib 构造期 swizzle -[AVCaptureVideoDataOutput setSampleBufferDelegate:queue:]
 *   2) App 设置采集代理时，顺带把「代理类」的
 *      captureOutput:didOutputSampleBuffer:fromConnection: 实现换掉
 *   3) 我们每次收到系统摄像头帧，就先看 USB 直连有没有新解码帧；
 *      有 —— 用我们的 CVPixelBuffer 造一个新的 CMSampleBuffer 传给下游
 *      没有 —— 原样透传系统摄像头帧
 *
 * 这样抖音/快手等走 AVFoundation 采集的 App 全部通吃，且没有任何外部依赖。
 */
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

#include <os/log.h>
#include "vcam_buffer.h"
#include <stdio.h>

static IMP  g_orig_setDelegate = NULL;
static void (*g_orig_didOutput)(id, SEL, id, CMSampleBufferRef, id) = NULL;
static long g_replaced_frames = 0;

void lzkj_hook_install(void);

/* ---------- 我们的 didOutput 实现 ---------- */

static void lzkj_didOutput(id self, SEL _cmd, id output,
                           CMSampleBufferRef sbuf, id connection) {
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
                if (g_orig_didOutput) {
                    g_orig_didOutput(self, _cmd, output, nsb, connection);
                }
                CFRelease(nsb);
                CVBufferRelease(px);
                if ((++g_replaced_frames & 0x3F) == 1) {
                    os_log(OS_LOG_DEFAULT, "[lzkj] 已注入 USB 帧 x%ld", g_replaced_frames);
                }
                return;
            }
        }
        CVBufferRelease(px);
    }

    /* 没有 USB 帧 —— 透传系统摄像头 */
    static long g_passthrough = 0;
    g_passthrough++;
    if ((g_passthrough & 0x3F) == 1) {
        os_log(OS_LOG_DEFAULT, "[lzkj] didOutput 透传 x%ld (缓冲空)", g_passthrough);
    }
    if (g_orig_didOutput) g_orig_didOutput(self, _cmd, output, sbuf, connection);
}

/* ---------- 给代理类装钩子 ---------- */

static void hook_delegate_class(id delegate) {
    if (!delegate) return;
    Class cls = object_getClass(delegate);
    if (!cls) return;

    SEL sel = NSSelectorFromString(@"captureOutput:didOutputSampleBuffer:fromConnection:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;   /* 这个代理不管视频，忽略 */

    IMP current = method_getImplementation(m);
    if (current == (IMP)lzkj_didOutput) return;   /* 已经换成我们的了 */

    const char *types = method_getTypeEncoding(m);
    IMP orig = method_getImplementation(m);

    if (class_addMethod(cls, sel, (IMP)lzkj_didOutput, types)) {
        /* 说明该 selector 原本继承自父类，add 成功 → orig 是父类实现 */
        g_orig_didOutput = (void (*)(id, SEL, id, CMSampleBufferRef, id))orig;
    } else {
        /* 本类自己实现了，直接替换 */
        g_orig_didOutput = (void (*)(id, SEL, id, CMSampleBufferRef, id))
            method_setImplementation(m, (IMP)lzkj_didOutput);
    }
    os_log(OS_LOG_DEFAULT, "[lzkj] 已接管采集代理: %{public}s", class_getName(cls));
}

/* ---------- swizzle setSampleBufferDelegate:queue: ---------- */

static void lzkj_setDelegate(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    hook_delegate_class(delegate);
    if (g_orig_setDelegate) {
        ((void (*)(id, SEL, id, dispatch_queue_t))g_orig_setDelegate)(
            self, _cmd, delegate, queue);
    }
}

/* ---------- 安装 ---------- */

void lzkj_hook_install(void) {
    Class cls = NSClassFromString(@"AVCaptureVideoDataOutput");
    if (!cls) {
        os_log(OS_LOG_DEFAULT, "[lzkj] 找不到 AVCaptureVideoDataOutput");
        return;
    }

    SEL sel = NSSelectorFromString(@"setSampleBufferDelegate:queue:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        os_log(OS_LOG_DEFAULT, "[lzkj] 找不到 setSampleBufferDelegate:queue:");
        return;
    }

    g_orig_setDelegate = method_setImplementation(m, (IMP)lzkj_setDelegate);
    os_log(OS_LOG_DEFAULT, "[lzkj] 采集入口 hook 已安装");
}
