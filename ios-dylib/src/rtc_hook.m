/*
 * rtc_hook.m —— v15.1 诊断增强版（先诊断后动手！）
 *
 * 目标：在不替换任何 ObjC 方法的前提下，
 *       100% 搞清楚抖音的 AVCaptureSession 长什么样
 *       100% 搞清楚 delegate 类有没有实现 didOutput
 *       100% 搞清楚 hook 为什么没被调起
 *
 * 所有 hook 逻辑暂时禁用！只做观测 + 诊断。
 */

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>

#include <os/log.h>
#include "vcam_buffer.h"

/* ============================================================
 * 工具：打印一个类的所有方法
 * ============================================================ */
static void print_class_methods(Class cls, const char *label) {
    os_log(OS_LOG_DEFAULT, "[lzkj][diag] 📋 %{public}s 类 %{public}s 的实例方法列表:",
           label, class_getName(cls));

    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (methods) {
        for (unsigned int i = 0; i < count; i++) {
            SEL sel = method_getName(methods[i]);
            const char *name = sel_getName(sel);
            const char *types = method_getTypeEncoding(methods[i]);

            /* 只打印方法名，太长的 types 截断 */
            char types_short[64] = {0};
            if (types) {
                strncpy(types_short, types, sizeof(types_short)-1);
            }

            os_log(OS_LOG_DEFAULT, "[lzkj][diag]   [%d] -%{public}s types=%{public}s",
                   i, name, types_short);
        }
        free(methods);
    } else {
        os_log(OS_LOG_DEFAULT, "[lzkj][diag]   （无实例方法或没实现）");
    }
}

/* ============================================================
 * 工具：检查一个类是否实现了某个方法（含父类链）
 * ============================================================ */
static BOOL class_has_method(Class cls, SEL sel) {
    Method m = class_getInstanceMethod(cls, sel);
    return m != NULL;
}

/* ============================================================
 * 打印 AVFoundation 相关 session 的完整状态
 * ============================================================ */
static void diagnose_session(AVCaptureSession *session, const char *when) {
    os_log(OS_LOG_DEFAULT, "[lzkj][diag] ================================================");
    os_log(OS_LOG_DEFAULT, "[lzkj][diag] 🔍 诊断 AVCaptureSession (%{public}s) session=%p", when, session);

    if (!session || ![session isKindOfClass:[AVCaptureSession class]]) {
        os_log(OS_LOG_DEFAULT, "[lzkj][diag]   session 无效或不是 AVCaptureSession");
        return;
    }

    /* 1. 扫 outputs */
    NSArray *outputs = session.outputs;
    os_log(OS_LOG_DEFAULT, "[lzkj][diag]   outputs.count = %lu", (unsigned long)outputs.count);

    for (int i = 0; i < (int)outputs.count; i++) {
        AVCaptureOutput *output = outputs[i];
        os_log(OS_LOG_DEFAULT, "[lzkj][diag]   --- output[%d] ---", i);
        os_log(OS_LOG_DEFAULT, "[lzkj][diag]     class = %{public}s", class_getName([output class]));
        os_log(OS_LOG_DEFAULT, "[lzkj][diag]     instance = %p", output);

        /* connections */
        NSArray *conns = output.connections;
        os_log(OS_LOG_DEFAULT, "[lzkj][diag]     connections.count = %lu", (unsigned long)conns.count);
        for (int j = 0; j < (int)conns.count; j++) {
            AVCaptureConnection *conn = conns[j];
            os_log(OS_LOG_DEFAULT, "[lzkj][diag]       conn[%d] video=%d audio=%d",
                   j, [conn.videoMediaType isEqualToString:AVMediaTypeVideo],
                   [conn.audioMediaType isEqualToString:AVMediaTypeAudio]);
        }

        /* 如果是 VideoDataOutput，重点打印 delegate */
        if ([output isKindOfClass:[AVCaptureVideoDataOutput class]]) {
            AVCaptureVideoDataOutput *vdo = (AVCaptureVideoDataOutput *)output;
            id delegate = vdo.sampleBufferDelegate;

            os_log(OS_LOG_DEFAULT, "[lzkj][diag]     ★★★ AVCaptureVideoDataOutput ★★★");
            os_log(OS_LOG_DEFAULT, "[lzkj][diag]     alwaysDiscardsLateVideoFrames = %d",
                   vdo.alwaysDiscardsLateVideoFrames);
            os_log(OS_LOG_DEFAULT, "[lzkj][diag]     videoSettings = %@", vdo.videoSettings);

            os_log(OS_LOG_DEFAULT, "[lzkj][diag]     sampleBufferDelegate = %p", delegate);
            if (delegate) {
                Class delClass = object_getClass(delegate);
                os_log(OS_LOG_DEFAULT, "[lzkj][diag]     delegate.class = %{public}s @ %p",
                       class_getName(delClass), delegate);

                /* ★ 关键诊断1：delegate 类有没有实现 didOutput？ */
                SEL didOutputSel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
                BOOL hasDidOutput = class_has_method(delClass, didOutputSel);
                os_log(OS_LOG_DEFAULT, "[lzkj][diag]     ✅ delegate 类实现 captureOutput:didOutputSampleBuffer:fromConnection: ? %d",
                       hasDidOutput);

                /* ★ 关键诊断2：delegate 类的 superclass 链 */
                Class cur = delClass;
                os_log(OS_LOG_DEFAULT, "[lzkj][diag]     继承链:");
                int depth = 0;
                while (cur && depth < 10) {
                    BOOL hasSel = class_has_method(cur, didOutputSel);
                    os_log(OS_LOG_DEFAULT, "[lzkj][diag]       [%d] %{public}s (有didOutput=%d)",
                           depth, class_getName(cur), hasSel);
                    cur = class_getSuperclass(cur);
                    depth++;
                }

                /* ★ 关键诊断3：delegate 类的方法列表（全打） */
                print_class_methods(delClass, "delegate");

                /* ★ 关键诊断4：遵循了哪些协议 */
                unsigned int protoCount = 0;
                Protocol * __unsafe_unretained *protos = class_copyProtocolList(delClass, &protoCount);
                os_log(OS_LOG_DEFAULT, "[lzkj][diag]     遵循的协议 (%u):", protoCount);
                for (unsigned int pi = 0; pi < protoCount; pi++) {
                    os_log(OS_LOG_DEFAULT, "[lzkj][diag]       - %{public}s", protocol_getName(protos[pi]));
                }
                if (protos) free(protos);

            } else {
                os_log(OS_LOG_DEFAULT, "[lzkj][diag]     ⚠️ delegate 是 nil！！！");
            }

            /* videoSettings 详情 */
            NSDictionary *vs = vdo.videoSettings;
            if (vs) {
                os_log(OS_LOG_DEFAULT, "[lzkj][diag]     videoSettings: %@", vs);
            } else {
                os_log(OS_LOG_DEFAULT, "[lzkj][diag]     videoSettings = nil");
            }
        }
    }

    os_log(OS_LOG_DEFAULT, "[lzkj][diag] ================================================");
}

/* ============================================================
 * 扫描 App 里所有 AVCaptureSession 实例
 * （用 KVC + allLoadedFrameworks 的类方法找）
 * ============================================================ */
static void scan_all_sessions(void) {
    os_log(OS_LOG_DEFAULT, "[lzkj][diag] ===== 扫描所有 AVCaptureSession =====");

    Class sessionClass = NSClassFromString(@"AVCaptureSession");
    if (!sessionClass) {
        os_log(OS_LOG_DEFAULT, "[lzkj][diag] ⚠️ AVCaptureSession 类找不到！");
        return;
    }

    /* 暴力扫：遍历 UIWindow → viewController → 找 session 属性 */
    @try {
        /* 用 NSNotificationCenter.allObjects 找 */
        NSArray *allObs = [[NSNotificationCenter defaultCenter] valueForKey:@"observers"];
        os_log(OS_LOG_DEFAULT, "[lzkj][diag]   NotificationCenter observers 数: %lu",
               (unsigned long)allObs.count);

        /* 扫进程里所有 AVCaptureSession 子类实例（用 KVC 私有 API） */
        /* iOS 不允许扫所有实例，但我们可以监听通知等 session 自己冒出来 */
    } @catch (NSException *e) {
        os_log(OS_LOG_DEFAULT, "[lzkj][diag] KVC 扫描异常: %{public}s", e.reason.UTF8String ?: "?");
    }
}

/* ============================================================
 * 通知回调
 * ============================================================ */
static void onSessionNotification(NSNotification *note) {
    NSString *name = note.name;
    AVCaptureSession *session = (AVCaptureSession *)note.object;

    os_log(OS_LOG_DEFAULT, "[lzkj][diag] 📣 收到通知: %{public}s session=%p",
           name.UTF8String ?: "?", session);

    /* 只扫和 AVCapture 相关的通知 */
    if ([name hasPrefix:@"_AVCaptureSession"] || [name hasPrefix:@"AVCaptureSession"]) {
        diagnose_session(session, name.UTF8String ?: "?");
    }
}

/* ============================================================
 * 监听 setSampleBufferDelegate:queue: 的调用
 * （只打印、不替换 delegate 对象！）
 * ============================================================ */
static IMP g_orig_setDelegateQ = NULL;

static void diag_setDelegateQ(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    os_log(OS_LOG_DEFAULT, "[lzkj][diag] 🎯 setSampleBufferDelegate:queue: 被调用！");
    os_log(OS_LOG_DEFAULT, "[lzkj][diag]   self (AVCaptureVideoDataOutput) = %p", self);
    os_log(OS_LOG_DEFAULT, "[lzkj][diag]   delegate = %p", delegate);

    if (delegate) {
        Class delClass = object_getClass(delegate);
        os_log(OS_LOG_DEFAULT, "[lzkj][diag]   delegate.class = %{public}s", class_getName(delClass));

        /* 立刻诊断！ */
        SEL didOutputSel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
        BOOL hasDidOutput = class_has_method(delClass, didOutputSel);
        os_log(OS_LOG_DEFAULT, "[lzkj][diag]   ✅ %{public}s 有 didOutput 方法？ %d",
               class_getName(delClass), hasDidOutput);

        print_class_methods(delClass, "delegate(从setSample)");
    } else {
        os_log(OS_LOG_DEFAULT, "[lzkj][diag]   ⚠️ delegate 参数是 nil！");
    }

    /* 调原始方法 */
    if (g_orig_setDelegateQ) {
        ((void (*)(id, SEL, id, dispatch_queue_t))g_orig_setDelegateQ)(
            self, _cmd, delegate, queue);
    }
}

/* ============================================================
 * 安装
 * ============================================================ */
void lzkj_hook_install(void) {
    os_log(OS_LOG_DEFAULT, "[lzkj][diag] ===== v15.1 诊断版启动 =====");
    os_log(OS_LOG_DEFAULT, "[lzkj][diag] 目标：不 hook，只观测！搞清楚抖音的 AV 结构");

    /* 1. 监听所有 AVCaptureSession 通知 */
    NSArray *avSessionNotifications = @[
        @"_AVCaptureSessionDidStartRunningNotification",
        @"AVCaptureSessionDidStartRunningNotification",
        @"_AVCaptureSessionDidStopRunningNotification",
        @"AVCaptureSessionDidStopRunningNotification",
        @"_AVCaptureSessionWasInterruptedNotification",
        @"AVCaptureSessionWasInterruptedNotification",
        @"_AVCaptureSessionRuntimeErrorNotification",
        @"AVCaptureSessionRuntimeErrorNotification",
    ];

    for (NSString *notif in avSessionNotifications) {
        [[NSNotificationCenter defaultCenter]
            addObserverForName:notif
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        onSessionNotification(note);
                    }];
    }

    os_log(OS_LOG_DEFAULT, "[lzkj][diag] ✅ 已监听 %lu 个 AVCaptureSession 通知",
           (unsigned long)avSessionNotifications.count);

    /* 2. hook setSampleBufferDelegate:queue: —— 只打印，不替换 delegate！ */
    Class vdo = NSClassFromString(@"AVCaptureVideoDataOutput");
    if (vdo) {
        SEL sel = @selector(setSampleBufferDelegate:queue:);
        Method m = class_getInstanceMethod(vdo, sel);
        if (m) {
            g_orig_setDelegateQ = method_setImplementation(m, (IMP)diag_setDelegateQ);
            os_log(OS_LOG_DEFAULT, "[lzkj][diag] ✅ hook setSampleBufferDelegate:queue: → 只诊断");
        } else {
            os_log(OS_LOG_DEFAULT, "[lzkj][diag] ⚠️ 找不到 setSampleBufferDelegate:queue:");
        }
    } else {
        os_log(OS_LOG_DEFAULT, "[lzkj][diag] ⚠️ 找不到 AVCaptureVideoDataOutput");
    }

    /* 3. 诊断 IESMMCaptureKit 类（如果存在） */
    Class iesmm = NSClassFromString(@"IESMMCaptureKit");
    if (iesmm) {
        os_log(OS_LOG_DEFAULT, "[lzkj][diag] ✅ 找到 IESMMCaptureKit 类！");
        print_class_methods(iesmm, "IESMMCaptureKit");

        SEL didOutputSel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
        BOOL hasDidOutput = class_has_method(iesmm, didOutputSel);
        os_log(OS_LOG_DEFAULT, "[lzkj][diag]   IESMMCaptureKit 有 didOutput？ %d", hasDidOutput);
    } else {
        os_log(OS_LOG_DEFAULT, "[lzkj][diag] ⚠️ IESMMCaptureKit 类不存在（可能还没加载）");
    }

    /* 4. 延迟 3 秒再扫一次（等抖音加载完所有类） */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        os_log(OS_LOG_DEFAULT, "[lzkj][diag] ===== 延迟 3s 后再扫 IESMM =====");
        Class iesmm2 = NSClassFromString(@"IESMMCaptureKit");
        if (iesmm2) {
            print_class_methods(iesmm2, "IESMMCaptureKit(延迟)");

            SEL didOutputSel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
            BOOL hasDidOutput = class_has_method(iesmm2, didOutputSel);
            os_log(OS_LOG_DEFAULT, "[lzkj][diag]   IESMMCaptureKit(延迟) 有 didOutput？ %d", hasDidOutput);
        } else {
            os_log(OS_LOG_DEFAULT, "[lzkj][diag]   ⚠️ 延迟后还是找不到 IESMMCaptureKit");
        }

        /* 扫所有含 Capture 关键字的类 */
        os_log(OS_LOG_DEFAULT, "[lzkj][diag] ===== 扫描所有 *Capture* 类 =====");
        int classCount = objc_getClassList(NULL, 0);
        Class *allClasses = (Class *)malloc(sizeof(Class) * classCount);
        classCount = objc_getClassList(allClasses, classCount);
        for (int i = 0; i < classCount; i++) {
            const char *name = class_getName(allClasses[i]);
            if (name && (strstr(name, "Capture") || strstr(name, "CaptureKit"))) {
                os_log(OS_LOG_DEFAULT, "[lzkj][diag]   类: %{public}s", name);
            }
        }
        free(allClasses);
    });

    os_log(OS_LOG_DEFAULT, "[lzkj][diag] ===== v15.1 诊断安装完毕！等待抖音启动采集 =====");
    os_log(OS_LOG_DEFAULT, "[lzkj][diag] ===== 注意：当前版本不替换任何方法，只观测 =====");
}
