/*
 * vtb_decoder.c —— Annex-B H.264 → VideoToolbox 硬解 → CVPixelBuffer 环缓冲
 *
 * v28 关键修复：
 *  1) 解码限流：在飞帧超过 3 个就丢新帧，避免 VT 队列堆积（堆积会把 App 拖到 Jetsam）
 *  2) 会话失效自愈：VT 报 -12903(kVTInvalidSessionErr)/-12909(BadData) 时销毁会话，
 *     等下一个 SPS/PPS + IDR 重建。以前会话一旦被打坏就被永久复用。
 *  3) 新会话必须从 IDR 开始喂，避免 mid-GOP 起喂直接 BadData
 *  4) 断连时 vtb_decoder_reset() —— 下一次连接一定是干净会话
 *  5) 日志带内存占用（resident MB），内存曲线可见
 */
#include <os/log.h>
#include <stdatomic.h>
#include <mach/mach.h>
#include "vtb_decoder.h"
#include "vcam_buffer.h"

#include <VideoToolbox/VideoToolbox.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_INFLIGHT 3

static VTDecompressionSessionRef g_session = NULL;
static CMVideoFormatDescriptionRef g_fmt = NULL;
static uint32_t g_sps_hash = 0;
static int g_width  = 0;
static int g_height = 0;

static atomic_int g_inflight   = 0;   // 已提交但未回调的帧数
static atomic_int g_need_idr   = 1;   // 新会话必须等 IDR
static atomic_int g_need_reset = 0;   // 出错，等重建
static long g_feed = 0, g_drop = 0, g_err = 0;

static double resident_mb(void) {
    struct mach_task_basic_info info;
    mach_msg_type_number_t cnt = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &cnt) != KERN_SUCCESS) return -1;
    return (double)info.resident_size / 1048576.0;
}

/* ---------------- Annex-B 扫描 ---------------- */

static size_t scan_start(const uint8_t *buf, size_t len, size_t from, size_t *sc_len) {
    size_t i = from;
    while (i + 3 <= len) {
        if (buf[i] == 0 && buf[i + 1] == 0 && buf[i + 2] == 1) {
            if (i > 0 && buf[i - 1] == 0) { *sc_len = 4; return i - 1; }
            *sc_len = 3; return i;
        }
        i++;
    }
    return (size_t)-1;
}

static uint32_t fnv1a(const uint8_t *p, size_t n) {
    uint32_t h = 2166136261u;
    for (size_t i = 0; i < n; i++) { h ^= p[i]; h *= 16777619u; }
    return h;
}

/* ---------------- 解码回调 ---------------- */

static long g_decoded_frames = 0;

static void vtb_decode_cb(void *decompressionOutputRefCon, void *sourceFrameRefCon,
                          OSStatus status, VTDecodeInfoFlags flags,
                          CVImageBufferRef image, CMTime pts, CMTime dur) {
    (void)decompressionOutputRefCon; (void)sourceFrameRefCon; (void)flags; (void)dur;
    atomic_fetch_sub(&g_inflight, 1);
    if (status != noErr || !image) {
        g_err++;
        /* 出错就把会话标记为待重建，别继续往坏会话里灌 */
        atomic_store(&g_need_reset, 1);
        if (g_err <= 5 || (g_err % 30) == 0) {
            os_log(OS_LOG_DEFAULT, "[lzkj] 解码回调失败 status=%d image=%p (err#%ld inflight=%d mem=%.0fMB)",
                   (int)status, image, g_err, atomic_load(&g_inflight), resident_mb());
        }
        return;
    }
    double sec = CMTimeGetSeconds(pts);
    uint64_t pts_us = (sec > 0) ? (uint64_t)(sec * 1000000.0) : 0;
    vcam_buffer_push(image, pts_us);
    g_decoded_frames++;
    if ((g_decoded_frames % 30) == 1) {
        os_log(OS_LOG_DEFAULT, "[lzkj] 已解码 %ld 帧 (feed=%ld drop=%ld err=%ld inflight=%d mem=%.0fMB)",
               g_decoded_frames, g_feed, g_drop, g_err, atomic_load(&g_inflight), resident_mb());
    }
}

/* ---------------- 会话管理 ---------------- */

static void destroy_session(void) {
    if (g_session) {
        VTDecompressionSessionWaitForAsynchronousFrames(g_session);
        VTDecompressionSessionInvalidate(g_session);
        CFRelease(g_session);
        g_session = NULL;
    }
    if (g_fmt) { CFRelease(g_fmt); g_fmt = NULL; }
    g_width = g_height = 0;
    g_sps_hash = 0;
    atomic_store(&g_inflight, 0);
}

void vtb_decoder_reset(void) {
    destroy_session();
    atomic_store(&g_need_idr, 1);
    atomic_store(&g_need_reset, 0);
    os_log(OS_LOG_DEFAULT, "[lzkj] 解码会话已重置 mem=%.0fMB", resident_mb());
}

static int ensure_session(const uint8_t *sps, size_t sps_len,
                          const uint8_t *pps, size_t pps_len) {
    uint32_t h = fnv1a(sps, sps_len) ^ (fnv1a(pps, pps_len) << 1);
    if (g_session && g_fmt && h == g_sps_hash) return 0;   /* 没变化，复用 */

    destroy_session();

    const uint8_t *params[2] = { sps, pps };
    size_t lens[2] = { sps_len, pps_len };

    OSStatus st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
        kCFAllocatorDefault, 2, params, lens, 4 /*NAL length size*/, &g_fmt);
    if (st != noErr) {
        os_log(OS_LOG_DEFAULT, "[lzkj] CreateFromH264ParameterSets 失败: %d", (int)st);
        return -1;
    }

    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(g_fmt);
    g_width = dims.width; g_height = dims.height;

    int fmt_type = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    CFNumberRef n_fmt = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &fmt_type);
    CFMutableDictionaryRef io = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    const void *keys[2] = { kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferIOSurfacePropertiesKey };
    const void *vals[2] = { n_fmt, io };
    CFDictionaryRef attrs = CFDictionaryCreate(
        kCFAllocatorDefault, keys, vals, 2,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

    VTDecompressionOutputCallbackRecord cb = { vtb_decode_cb, NULL };
    st = VTDecompressionSessionCreate(kCFAllocatorDefault, g_fmt, NULL, attrs, &cb, &g_session);

    CFRelease(attrs);
    CFRelease(io);
    CFRelease(n_fmt);

    if (st != noErr) {
        os_log(OS_LOG_DEFAULT, "[lzkj] VTDecompressionSessionCreate 失败: %d", (int)st);
        CFRelease(g_fmt); g_fmt = NULL;
        return -2;
    }

    g_sps_hash = h;
    atomic_store(&g_need_idr, 1);     // 新会话必须等 IDR
    os_log(OS_LOG_DEFAULT, "[lzkj] VT 会话就绪 %dx%d mem=%.0fMB", g_width, g_height, resident_mb());
    return 0;
}

/* ---------------- 公开 API ---------------- */

int vtb_decoder_init(void) {
    vcam_buffer_init(4);
    return 0;
}

int vtb_decoder_feed(const uint8_t *au, size_t au_len, uint64_t pts_us) {
    if (!au || au_len < 5) return -1;

    /* 0) 上一次解码出错 → 会话作废，等重建 */
    if (atomic_load(&g_need_reset)) {
        destroy_session();
        atomic_store(&g_need_reset, 0);
        atomic_store(&g_need_idr, 1);
    }

    /* 1) 限流：解码跟不上就丢帧，绝不堆积（堆积 = 内存爆 = Jetsam 杀 App） */
    if (atomic_load(&g_inflight) >= MAX_INFLIGHT) {
        g_drop++;
        return 0;
    }

    /* 2) Annex-B 拆 NAL */
    size_t sc_len = 0;
    size_t sc = scan_start(au, au_len, 0, &sc_len);
    if (sc == (size_t)-1) return -2;

    const uint8_t *sps = NULL, *pps = NULL;
    size_t sps_len = 0, pps_len = 0;
    int is_idr = 0;

    uint8_t *avcc = (uint8_t *)malloc(au_len + 64);
    if (!avcc) return -3;
    size_t avcc_len = 0;
    int vcl_count = 0;

    while (sc != (size_t)-1) {
        size_t nal_start = sc + sc_len;
        size_t next_sc_len = 0;
        size_t next_sc = scan_start(au, au_len, nal_start, &next_sc_len);
        size_t nal_end = (next_sc == (size_t)-1) ? au_len : next_sc;
        if (nal_end <= nal_start) break;

        const uint8_t *n = au + nal_start;
        size_t n_len = nal_end - nal_start;
        uint8_t t = n[0] & 0x1F;

        if (t == 7) { sps = n; sps_len = n_len; }
        else if (t == 8) { pps = n; pps_len = n_len; }
        else if (t >= 1 && t <= 5) {
            if (t == 5) is_idr = 1;
            if (avcc_len + 4 + n_len <= au_len + 64) {
                avcc[avcc_len++] = (uint8_t)(n_len >> 24);
                avcc[avcc_len++] = (uint8_t)(n_len >> 16);
                avcc[avcc_len++] = (uint8_t)(n_len >> 8);
                avcc[avcc_len++] = (uint8_t)(n_len);
                memcpy(avcc + avcc_len, n, n_len);
                avcc_len += n_len;
                vcl_count++;
            }
        }
        sc = next_sc; sc_len = next_sc_len;
    }

    g_feed++;

    if (sps && pps) {
        int rc = ensure_session(sps, sps_len, pps, pps_len);
        if (rc != 0) { free(avcc); g_drop++; return rc; }
    }

    if (!g_session || vcl_count == 0) { free(avcc); g_drop++; return 0; }

    /* 3) 新会话必须从 IDR 开始，否则必 BadData */
    if (atomic_load(&g_need_idr)) {
        if (!is_idr) { free(avcc); g_drop++; return 0; }
        atomic_store(&g_need_idr, 0);
    }

    /* 4) 拷到 CMBlockBuffer（VT 异步，不能引用临时内存） */
    CMBlockBufferRef block = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault, NULL, avcc_len, kCFAllocatorDefault, NULL,
        0, avcc_len, kCMBlockBufferAssureMemoryNowFlag, &block);
    if (st != noErr) { free(avcc); return -4; }

    st = CMBlockBufferReplaceDataBytes(avcc, block, 0, avcc_len);
    free(avcc);
    if (st != noErr) { CFRelease(block); return -5; }

    CMSampleTimingInfo timing = {
        .duration = CMTimeMake(1, 30),
        .presentationTimeStamp = CMTimeMake((int64_t)pts_us, 1000000),
        .decodeTimeStamp = kCMTimeInvalid,
    };
    CMSampleBufferRef sample = NULL;
    st = CMSampleBufferCreateReady(kCFAllocatorDefault, block, g_fmt,
                                   1, 1, &timing, 0, NULL, &sample);
    CFRelease(block);
    if (st != noErr || !sample) return -6;

    VTDecodeFrameFlags flags = kVTDecodeFrame_EnableAsynchronousDecompression;
    VTDecodeInfoFlags out_flags = 0;
    atomic_fetch_add(&g_inflight, 1);
    OSStatus rc = VTDecompressionSessionDecodeFrame(g_session, sample, flags, NULL, &out_flags);
    CFRelease(sample);

    if (rc != noErr) {
        atomic_fetch_sub(&g_inflight, 1);
        g_err++;
        atomic_store(&g_need_reset, 1);
        if (g_err <= 5 || (g_err % 30) == 0) {
            os_log(OS_LOG_DEFAULT, "[lzkj] VTDecodeFrame 失败 rc=%d (err#%ld mem=%.0fMB)",
                   (int)rc, g_err, resident_mb());
        }
        return -7;
    }
    return 0;
}

void vtb_decoder_free(void) {
    destroy_session();
    vcam_buffer_free();
}

void vtb_decoder_get_stats(vtb_decoder_stats_t *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->feed     = (uint64_t)__atomic_load_n(&g_feed, __ATOMIC_RELAXED);
    out->decoded  = (uint64_t)__atomic_load_n(&g_decoded_frames, __ATOMIC_RELAXED);
    out->dropped  = (uint64_t)__atomic_load_n(&g_drop, __ATOMIC_RELAXED);
    out->errors   = (uint64_t)__atomic_load_n(&g_err, __ATOMIC_RELAXED);
    out->width    = g_width;
    out->height   = g_height;
    out->session  = (g_session != NULL) ? 1 : 0;
    out->inflight = atomic_load(&g_inflight);
}
