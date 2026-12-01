//
//  rtc_hook.m
//  用 libsubstrate hook 抖音 camera 输入
//
//  策略（从易到难，按顺序尝试）：
//  1) Hook AVCaptureVideoDataOutputSampleBufferDelegate — 系统层，兼容所有走 AVCaptureSession 的 app
//  2) Hook ByteRTC / NicorTC 的 camera manager — 抖音内部摄像头管理
//  3) 直接写一个假的 AVCaptureDeviceInputSource — 自定义 UVC 设备
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <substrate.h>

#include "vcam_buffer.h"

// 原始 delegate 方法 IMP，保存下来我们在自己的 impl 里调用
static void (*orig_captureOutput_didOutputSampleBuffer_fromConnection_)(
    id, SEL, id, CMSampleBufferRef, id);

static void (*orig_captureOutput_didDropSampleBuffer_fromConnection_)(
    id, SEL, id, CMSampleBufferRef, id);

// ========= Hook 实现 =========

static void hooked_captureOutput_didOutputSampleBuffer_fromConnection_(
    id self, SEL _cmd, id output, CMSampleBufferRef sampleBuffer, id connection
) {
    // 尝试替换 sampleBuffer 里的 CVPixelBuffer 为我们的帧
    CVPixelBufferRef our = vcam_buffer_pop_latest(NULL);
    if (our) {
        // 用我们的 CVPixelBuffer 构造新的 CMSampleBuffer
        // 简化做法：替换原 sampleBuffer 的 image buffer
        CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
        CMTimeStampts pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);

        CMSampleBufferRef newSample = NULL;
        OSStatus st = CMSampleBufferCreateReadyWithImageBuffer(
            kCFAllocatorDefault, our, fmt, pts, &newSample);
        CVBufferRelease(our);

        if (st == noErr && newSample) {
            orig_captureOutput_didOutputSampleBuffer_fromConnection_(
                self, _cmd, output, newSample, connection);
            CFRelease(newSample);
            return;
        }
    }

    // 没我们的帧，走原始摄像头
    orig_captureOutput_didOutputSampleBuffer_fromConnection_(
        self, _cmd, output, sampleBuffer, connection);
}

// ========= Constructor: 安装 hook =========

__attribute__((constructor))
static void rtc_hook_init(void) {
    // 找 AVCaptureVideoDataOutputSampleBufferDelegate 的 didOutput 实现
    // 这个 delegate 没有固定类，它是用户实现的 protocol
    // 所以我们 hook 的是 —— 所有实现了这个 protocol 的类的这个 selector
    // 实际上 substrate 支持 MSHookMessageEx 对任意 Class 做 hook
    // 但更简单的是：先 hook AVCaptureSession 的 startRunning / setDelegate:

    Class AVCapSessionCls = NSClassFromString(@"AVCaptureSession");
    Class AVCapVidOutputCls = NSClassFromString(@"AVCaptureVideoDataOutput");

    fprintf(stderr, "[lzkj hook] AVCaptureSession=%p VideoOutput=%p\n",
            AVCapSessionCls, AVCapVidOutputCls);

    if (AVCapSessionCls) {
        // Hook [AVCaptureSession startRunning] — 调试用
        Method m = class_getInstanceMethod(AVCapSessionCls, @selector(startRunning));
        if (m) fprintf(stderr, "[lzkj hook] ✅ found startRunning\n");
    }

    // 真正的 hook 策略：遍历所有类，找实现了 didOutputSampleBuffer 的
    // 然后用 substrate 替换它们的 IMP
    //
    // 但更优雅的方案：直接 swizzle AVCaptureSession 内部的 video output delegate 设置
    // 让我们把自己插到中间

    // 方案 B：自定义 AVCaptureSession delegate proxy
    // 等 v1 基本视频链路跑通后再做这个 hook，先让 PC 端能推到我们的 dylib

    fprintf(stderr, "[lzkj hook] hook framework ready — v1: use substrate to hook later\n");
}
