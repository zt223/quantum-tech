#pragma once
#include <CoreFoundation/CoreFoundation.h>
#include <CoreVideo/CoreVideo.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// 初始化 VideoToolbox 解码器。成功返回 0。
int vtb_decoder_init(void);

// 喂一帧 Annex-B H.264 AU。成功返回 0。
// 解码结果通过 vcam_buffer_push() 存到全局帧缓冲。
int vtb_decoder_feed(const uint8_t *au, size_t au_len, uint64_t pts_us);

// 重置解码会话（USB 断开时调用）：下一次连接一定用干净会话，
// 避免把上一次残留的坏会话（kVTInvalidSessionErr）带到新连接。
void vtb_decoder_reset(void);

// 释放
void vtb_decoder_free(void);

#ifdef __cplusplus
}
#endif
