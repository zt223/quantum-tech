#pragma once
#include "hjud.h"
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*hjud_frame_cb_t)(const hjud_frame_t *frame, void *userdata);

// 启动监听。成功返回 0。内部起一个后台 pthread，收到帧后回调 cb。
int usb_direct_start(hjud_frame_cb_t cb, void *userdata);

// 停止
void usb_direct_stop(void);

// 当前状态
int usb_direct_is_running(void);

// 运行统计（面板显示用）
typedef struct {
    int32_t  running;      // 1=正在监听
    int32_t  connected;    // 1=PC 已连上
    uint64_t video_frames; // 本次连接收到的视频帧
    uint64_t video_bytes;  // 本次连接收到的视频字节
    uint64_t last_us;      // 最后一帧时间戳
} usb_direct_stats_t;

void usb_direct_get_stats(usb_direct_stats_t *out);

#ifdef __cplusplus
}
#endif
