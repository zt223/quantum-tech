//
//  vcam_bridge.m
//  把 HJUD 帧回调接到 VT 解码器 + buffer
//  以及 AudioUnit 音频桥接
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <pthread.h>

#include "hjud.h"
#include "usb_direct.h"
#include "vtb_decoder.h"
#include "vcam_buffer.h"

// ============ 视频回调 ============

static void frame_callback(const hjud_frame_t *frame, void *userdata) {
    if (!frame) return;
    switch (frame->type) {
        case HJUD_HELLO:
        case HJUD_HELLO_ACK:
        case HJUD_PING:
        case HJUD_PONG:
        case HJUD_END:
            // 控制帧，暂时只打日志
            fprintf(stderr, "[lzkj] ctrl frame type=%u seq=%u\n",
                    frame->type, frame->sequence);
            break;
        case HJUD_VIDEO:
            if (frame->payload_len > 0 && frame->payload_len <= HJUD_MAX_VIDEO) {
                vtb_decoder_feed(frame->payload, frame->payload_len, frame->pts_us);
            }
            break;
        case HJUD_AUDIO:
            // 音频先跳过，video 通了再加
            break;
        default:
            break;
    }
}

// ============ 音频占位（PCM S16LE 48kHz 2ch → AudioUnit render callback） ============

// TODO: 接入 AudioUnit RemoteIO (render callback) 把 PCM 喂进音频采集接口
// 这是 v2 功能，先把 video 跑通

// ============ dylib 初始化 ============

__attribute__((constructor))
static void lzkj_dylib_init(void) {
    fprintf(stderr, "\n[lzkj] ========== 量子科技 iOS VCam dylib 加载 ==========\n");
    fprintf(stderr, "[lzkj] 协议: HJUD v1  port: 38471\n");

    // 1) 初始化帧缓冲 + VT 解码器
    vtb_decoder_init();

    // 2) 启动 USB Direct 监听线程
    int rc = usb_direct_start(frame_callback, NULL);
    if (rc == 0) {
        fprintf(stderr, "[lzkj] ✅ USB Direct listening on 127.0.0.1:38471\n");
    } else {
        fprintf(stderr, "[lzkj] ❌ USB Direct failed: %d\n", rc);
    }

    // 3) Hook camera — 下一个模块做
    fprintf(stderr, "[lzkj] ========== 初始化完成 ==========\n\n");
}

__attribute__((destructor))
static void lzkj_dylib_fini(void) {
    fprintf(stderr, "[lzkj] 量子科技 iOS VCam dylib 卸载\n");
    usb_direct_stop();
    vtb_decoder_free();
}
