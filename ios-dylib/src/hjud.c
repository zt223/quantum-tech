#include <syslog.h>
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
    if (t != HJUD_VIDEO && t != HJUD_AUDIO && t != HJUD_HELLO
        && t != HJUD_PING && t != HJUD_HELLO_ACK && t != HJUD_PONG && t != HJUD_END) {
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
