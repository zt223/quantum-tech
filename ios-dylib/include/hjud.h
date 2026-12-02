/*
 * HJUD v1 协议 —— 32字节大端帧头 + 负载
 * 与 PC 端 Rust usb_direct.rs 1:1 对齐
 *
 *  0  magic[4] = "HJUD"
 *  4  version  = 1
 *  5  type     = HELLO=1 HELLO_ACK=2 PING=3 PONG=4 VIDEO=16 AUDIO=17 END=18 ERROR=255
 *  6  flags    (u16 BE) KEYFRAME=0x0001 DISCONTINUITY=0x0002
 *  8  generation (u32 BE)
 * 12  sequence   (u32 BE)
 * 16  pts_us     (u64 BE)
 * 24  payload_len (u32 BE)
 * 28  reserved   = 0
 * 32..N  payload
 *
 * VIDEO(16) -> Annex-B H.264 AU
 * AUDIO(17) -> PCM S16LE 48kHz 2ch 10ms = 19200 bytes
 */
#pragma once
#include <stdint.h>
#include <stddef.h>

#define HJUD_HEADER_BYTES 32
#define HJUD_PORT         38471
#define HJUD_MAX_VIDEO    (8 * 1024 * 1024)
#define HJUD_MAX_AUDIO    (256 * 1024)
#define HJUD_AUDIO_PACKET (480 * 2 * 2)  // 480 frames * 2 ch * 2 bytes = 19200

typedef enum {
    HJUD_HELLO     = 1,
    HJUD_HELLO_ACK = 2,
    HJUD_PING      = 3,
    HJUD_PONG      = 4,
    HJUD_VIDEO     = 16,
    HJUD_AUDIO     = 17,
    HJUD_END       = 18,
    HJUD_ERROR     = 255,
} hjud_type_t;

typedef struct {
    hjud_type_t type;
    uint16_t    flags;        // KEYFRAME=0x0001 DISCONTINUITY=0x0002
    uint32_t    generation;
    uint32_t    sequence;
    uint64_t    pts_us;
    const uint8_t *payload;   // 指向外部 buffer
    size_t       payload_len;
} hjud_frame_t;

// 从字节流里解析一帧。成功返回 0，*consumed 写入消费的字节数
int hjud_parse(const uint8_t *data, size_t len, hjud_frame_t *out, size_t *consumed);

// 构造一帧（大端 32 字节头 + 负载），写入 out，返回总字节数。
// out 容量必须 >= HJUD_HEADER_BYTES + payload_len。与 PC 端 Frame::encode 1:1 对齐。
size_t hjud_build(uint8_t *out, size_t cap, hjud_type_t type, uint16_t flags,
                  uint32_t generation, uint32_t sequence, uint64_t pts_us,
                  const uint8_t *payload, size_t payload_len);

// flags helper
static inline int hjud_is_keyframe(uint16_t f) { return (f & 1) != 0; }
