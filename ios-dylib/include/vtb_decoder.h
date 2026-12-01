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

// 释放
void vtb_decoder_free(void);

#ifdef __cplusplus
}
#endif
