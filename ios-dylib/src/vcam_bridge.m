/*
 * vcam_bridge.m —— dylib 入口
 *
 * 修 v19：constructor 里绝对不能做 ObjC runtime 操作！
 *   constructor 在 dyld load 阶段执行，此时 ObjC runtime 可能还没
 *   完全初始化好。objc_getClassList 等函数会加 runtime lock，
 *   如果此时 runtime 正在加载类 → 死锁 → App 启动黑屏卡死！
 *
 *   解法：constructor 里只做纯 C 初始化（无 ObjC 消息），
 *   用 dispatch_async 把 ObjC 相关操作（hook 安装、NSNotification）
 *   扔到主线程空闲时执行（等 ObjC runtime ready）。
 */
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>

#include <os/log.h>
#include "hjud.h"
#include "usb_direct.h"
#include "vtb_decoder.h"
#include "vcam_buffer.h"

#include <stdio.h>

extern void lzkj_hook_install(void);

static void on_frame(const hjud_frame_t *frame, void *userdata) {
    (void)userdata;
    if (!frame) return;

    switch (frame->type) {
        case HJUD_VIDEO:
            if (frame->payload_len > 0 && frame->payload_len <= HJUD_MAX_VIDEO) {
                vtb_decoder_feed(frame->payload, frame->payload_len, frame->pts_us);
            }
            break;
        case HJUD_HELLO:
        case HJUD_HELLO_ACK:
        case HJUD_PING:
        case HJUD_PONG:
        case HJUD_END:
        case HJUD_AUDIO:
        case HJUD_ERROR:
        default:
            break;
    }
}

/* ===== 兼容四海 loadcontrol 的导出符号 =====
 * VCamLocalVideoV2 是动态加载的 dylib，四海原版导出这 4 个符号，
 * loadcontrol 通过 dlopen + dlsym 它们来识别/初始化 VCam 模块。
 */
__attribute__((visibility("default"), used))
int VCamLocalVideoV2 = 1;

__attribute__((visibility("default"), used))
int VCamLocalVideoV2ABIVersion = 326;

__attribute__((visibility("default"), used))
const char VCamLocalVideoV2BuildInfo[] =
    "VCam local-video v3.8.26; iOS 14+; USB Direct (lzkj)";

__attribute__((visibility("default"), used))
void VCamLocalVideoV2LoadMarker(void) {
    static int done = 0;
    if (done) return;
    done = 1;
    os_log(OS_LOG_DEFAULT, "[lzkj] VCamLocalVideoV2LoadMarker 被调用");
    if (!usb_direct_is_running()) {
        usb_direct_start(on_frame, NULL);
    }
}

/*
 * 所有 ObjC 相关初始化放到这里，由 constructor dispatch 过来
 * 此时 ObjC runtime 已经 ready（dispatch_async 到 main queue）
 */
static void lzkj_objc_init(void) {
    os_log(OS_LOG_DEFAULT, "[lzkj] ===== ObjC runtime ready，开始 hook =====");
    lzkj_hook_install();
    os_log(OS_LOG_DEFAULT, "[lzkj] ===== hook 安装完毕 =====");
}

__attribute__((constructor))
static void lzkj_dylib_init(void) {
    os_log(OS_LOG_DEFAULT, "[lzkj] ===== 量子科技 VCam v19 启动 =====");

    /* 1. 纯 C 初始化 —— constructor 安全 */
    vtb_decoder_init();

    /* 2. USB 直连监听 —— 纯 C socket，constructor 安全 */
    if (usb_direct_start(on_frame, NULL) == 0) {
        os_log(OS_LOG_DEFAULT, "[lzkj] USB 直连监听 127.0.0.1:%d", HJUD_PORT);
    } else {
        os_log(OS_LOG_DEFAULT, "[lzkj] USB 直连监听失败（可能已在运行）");
    }

    /* 3. ObjC 相关操作（hook_class_tree 里有 objc_getClassList！）
     *    绝对不能在 constructor 直接调。dispatch_after 2 秒到 main queue，
     *    确保 dyld 完成所有 dylib 加载 + App 自己的 +load/constructor 都跑完了，
     *    ObjC runtime 完全 ready 再 hook。双重保险！ */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        lzkj_objc_init();
    });

    os_log(OS_LOG_DEFAULT, "[lzkj] ===== constructor 完成，ObjC init 已延迟 2s 排队 =====");
}

__attribute__((destructor))
static void lzkj_dylib_fini(void) {
    usb_direct_stop();
    vtb_decoder_free();
}
