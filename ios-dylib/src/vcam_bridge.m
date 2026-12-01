/*
 * vcam_bridge.m —— dylib 入口：起 USB 直连监听 → HJUD 解帧 → VT 解码 → 帧缓冲
 *                 同时安装摄像头采集 hook
 */
#import <Foundation/Foundation.h>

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

__attribute__((constructor))
static void lzkj_dylib_init(void) {
    fprintf(stderr, "\n[lzkj] ===== 量子科技 VCam 启动 =====\n");

    vtb_decoder_init();
    lzkj_hook_install();

    if (usb_direct_start(on_frame, NULL) == 0) {
        fprintf(stderr, "[lzkj] USB 直连监听 127.0.0.1:%d\n", HJUD_PORT);
    } else {
        fprintf(stderr, "[lzkj] USB 直连监听失败\n");
    }

    fprintf(stderr, "[lzkj] ===== 初始化完成 =====\n\n");
}

__attribute__((destructor))
static void lzkj_dylib_fini(void) {
    usb_direct_stop();
    vtb_decoder_free();
}
