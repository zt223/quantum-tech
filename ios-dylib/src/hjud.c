#include "hjud.h"
#include <string.h>

static inline uint16_t be16(const uint8_t *p) {
    return ((uint16_t)p[0] << 8) | p[1];
}
static inline uint32_t be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16)
         | ((uint32_t)p[2] << 8)  | p[3];
}
static inline uint64_t be64(const uint8_t *p) {
    return ((uint64_t)p[0] << 56) | ((uint64_t)p[1] << 48)
         | ((uint64_t)p[2] << 40) | ((uint64_t)p[3] << 32)
         | ((uint64_t)p[4] << 24) | ((uint64_t)p[5] << 16)
         | ((uint64_t)p[6] << 8)  | p[7];
}

int hjud_parse(const uint8_t *data, size_t len, hjud_frame_t *out, size_t *consumed) {
    if (len < HJUD_HEADER_BYTES) return -1;
    if (memcmp(data, "HJUD", 4) != 0) return -2;
    if (data[4] != 1) return -3;  // version != 1

    uint8_t t = data[5];
    // 只接受我们关心的类型
    // ERROR(255) 也要收：四海 PC 端遇到内部异常会发 ERROR 帧，
    // 若不在白名单里会被当成坏帧触发重新同步，把后续正常帧一起丢掉。
    if (t != HJUD_VIDEO && t != HJUD_AUDIO && t != HJUD_HELLO
        && t != HJUD_PING && t != HJUD_HELLO_ACK && t != HJUD_PONG && t != HJUD_END
        && t != HJUD_ERROR) {
        return -4;
    }

    uint32_t pl = be32(&data[24]);
    if (pl > HJUD_MAX_VIDEO) return -5;
    if (HJUD_HEADER_BYTES + pl > len) return -6;  // 数据不够

    uint32_t reserved = be32(&data[28]);
    if (reserved != 0) return -7;

    out->type        = (hjud_type_t)t;
    out->flags       = be16(&data[6]);
    out->generation  = be32(&data[8]);
    out->sequence    = be32(&data[12]);
    out->pts_us      = be64(&data[16]);
    out->payload     = &data[HJUD_HEADER_BYTES];
    out->payload_len = pl;
    *consumed        = HJUD_HEADER_BYTES + pl;
    return 0;
}

static inline void put16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v >> 8); p[1] = (uint8_t)v;
}
static inline void put32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24); p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);  p[3] = (uint8_t)v;
}
static inline void put64(uint8_t *p, uint64_t v) {
    p[0] = (uint8_t)(v >> 56); p[1] = (uint8_t)(v >> 48);
    p[2] = (uint8_t)(v >> 40); p[3] = (uint8_t)(v >> 32);
    p[4] = (uint8_t)(v >> 24); p[5] = (uint8_t)(v >> 16);
    p[6] = (uint8_t)(v >> 8);  p[7] = (uint8_t)v;
}

size_t hjud_build(uint8_t *out, size_t cap, hjud_type_t type, uint16_t flags,
                  uint32_t generation, uint32_t sequence, uint64_t pts_us,
                  const uint8_t *payload, size_t payload_len) {
    if (!out || cap < HJUD_HEADER_BYTES + payload_len) return 0;
    memcpy(out, "HJUD", 4);
    out[4] = 1;
    out[5] = (uint8_t)type;
    put16(out + 6, flags);
    put32(out + 8, generation);
    put32(out + 12, sequence);
    put64(out + 16, pts_us);
    put32(out + 24, (uint32_t)payload_len);
    put32(out + 28, 0);
    if (payload_len && payload) memcpy(out + HJUD_HEADER_BYTES, payload, payload_len);
    return HJUD_HEADER_BYTES + payload_len;
}
