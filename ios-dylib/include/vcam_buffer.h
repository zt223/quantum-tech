#pragma once
#include <CoreVideo/CoreVideo.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

int  vcam_buffer_init(int capacity);
void vcam_buffer_free(void);

// 生产者：VideoToolbox 解码回调调用
void vcam_buffer_push(CVImageBufferRef pixel, uint64_t pts_us);

// 消费者：hook camera 时取最新帧。返回 CVBufferRetain 的引用，调用方要 Release。
CVImageBufferRef vcam_buffer_pop_latest(uint64_t *pts_us);

// 当前缓冲里有多少帧（面板显示用）
int  vcam_buffer_count(void);

#ifdef __cplusplus
}
#endif
