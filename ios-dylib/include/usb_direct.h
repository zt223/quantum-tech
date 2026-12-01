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

#ifdef __cplusplus
}
#endif
