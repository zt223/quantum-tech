/*
 * vcam_bridge.m —— dylib 入口：起 USB 直连监听 → HJUD 解帧 → VT 解码 → 帧缓冲
 *                 同时安装摄像头采集 hook
 */
#import <Foundation/Foundation.h>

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
 * 自研版缺了这些符号 → loadcontrol 判定模块无效 → 不启动 USB 直连
 * → iPhone 端 38471 不监听 → PC 端报 "iPhone not in VCam mode"。
 *
 * 必须用 visibility("default") + used，防止 dead_strip / 默认隐藏把它们干掉。
 */
/* 注意：C 编译器会自动在符号名前加一个下划线，所以这里源码写
 * VCamLocalVideoV2（无前导下划线），导出的 Mach-O 符号才是
 * _VCamLocalVideoV2（一个下划线），与四海原版一致。 */
__attribute__((visibility("default"), used))
int VCamLocalVideoV2 = 1;

__attribute__((visibility("default"), used))
int VCamLocalVideoV2ABIVersion = 326;

__attribute__((visibility("default"), used))
const char VCamLocalVideoV2BuildInfo[] =
    "VCam local-video v3.8.26; iOS 14+; USB Direct (lzkj)";

/* LoadMarker: loadcontrol 调用它确认模块已加载并触发初始化。
 * 用最保守的无参无返回约定；内部做幂等初始化，确保 38471 监听起来。 */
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

__attribute__((constructor))
static void lzkj_dylib_init(void) {
    os_log(OS_LOG_DEFAULT, "[lzkj] ===== 量子科技 VCam 启动 =====");

    vtb_decoder_init();
    lzkj_hook_install();

    if (usb_direct_start(on_frame, NULL) == 0) {
        os_log(OS_LOG_DEFAULT, "[lzkj] USB 直连监听 127.0.0.1:%d", HJUD_PORT);
    } else {
        os_log(OS_LOG_DEFAULT, "[lzkj] USB 直连监听失败");
    }

    os_log(OS_LOG_DEFAULT, "[lzkj] ===== 初始化完成 =====");
}

__attribute__((destructor))
static void lzkj_dylib_fini(void) {
    usb_direct_stop();
    vtb_decoder_free();
}
