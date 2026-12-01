/*
 * vtb_decoder.c —— Annex-B H.264 → VideoToolbox 硬解 → CVPixelBuffer 环缓冲
 *
 * 关键点：
 *  1) 从流里抓 SPS(7)/PPS(8)，用 CMVideoFormatDescriptionCreateFromH264ParameterSets 建格式描述
 *  2) 再把 VCL NAL(1..5) 转成 AVCC（4 字节大端长度前缀）作为样本数据
 *  3) 用格式描述 + AVCC 建 CMSampleBuffer，送 VTDecompressionSession 解码
 *  4) 解码回调把 CVPixelBuffer 推进 vcam_buffer
 */
#include <os/log.h>
#include "vtb_decoder.h"
#include "vcam_buffer.h"

#include <VideoToolbox/VideoToolbox.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_NAL 64

static VTDecompressionSessionRef g_session = NULL;
static CMVideoFormatDescriptionRef g_fmt = NULL;
static uint32_t g_sps_hash = 0;
static int g_width  = 0;
static int g_height = 0;

/* ---------------- Annex-B 扫描 ---------------- */

/* 从 from 开始找起始码；返回评审后的起始码偏移，*sc_len 写 3 或 4。
 * 若命中 3 字节起始码且前一字节为 0，则判定是 4 字节起始码（并回收前导 0）。 */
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
    if (status != noErr || !image) {
        os_log(OS_LOG_DEFAULT, "[lzkj] 解码回调失败 status=%d image=%p", (int)status, image);
        return;
    }
    double sec = CMTimeGetSeconds(pts);
    uint64_t pts_us = (sec > 0) ? (uint64_t)(sec * 1000000.0) : 0;
    vcam_buffer_push(image, pts_us);
    g_decoded_frames++;
    if ((g_decoded_frames & 0x3F) == 1) {
        os_log(OS_LOG_DEFAULT, "[lzkj] 已解码 %ld 帧", g_decoded_frames);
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

    /* 目标像素格式：摄像头常用的 NV12 视频范围，RTC 编码器最兼容 */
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
    os_log(OS_LOG_DEFAULT, "[lzkj] VT 会话就绪 %dx%d", g_width, g_height);
    return 0;
}

/* ---------------- 公开 API ---------------- */

int vtb_decoder_init(void) {
    vcam_buffer_init(6);
    return 0;
}

int vtb_decoder_feed(const uint8_t *au, size_t au_len, uint64_t pts_us) {
    if (!au || au_len < 5) return -1;

    /* 1) 先把 Annex-B 拆成 NAL 列表 */
    size_t sc_len = 0;
    size_t sc = scan_start(au, au_len, 0, &sc_len);
    if (sc == (size_t)-1) return -2;

    const uint8_t *sps = NULL, *pps = NULL;
    size_t sps_len = 0, pps_len = 0;

    /* AVCC 输出缓冲（最多和输入一样大） */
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
        /* SPS/PPS/SEI/AUD 不进样本数据 */

        sc = next_sc; sc_len = next_sc_len;
    }

    if (sps && pps) {
        int rc = ensure_session(sps, sps_len, pps, pps_len);
        if (rc != 0) { free(avcc); return rc; }
    }

    static long g_feed_count = 0;
    g_feed_count++;
    if (!g_session || vcl_count == 0) {
        if ((g_feed_count & 0x1F) == 1) {
            os_log(OS_LOG_DEFAULT, "[lzkj] feed#%ld au=%d sps=%d pps=%d vcl=%d session=%d",
                   g_feed_count, (int)au_len, sps ? 1 : 0, pps ? 1 : 0, vcl_count, g_session ? 1 : 0);
        }
        free(avcc); return 0;
    }

    /* 2) 拷贝到 CMBlockBuffer（VT 异步解码，不能引用我们的临时内存） */
    CMBlockBufferRef block = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault, NULL, avcc_len, kCFAllocatorDefault, NULL,
        0, avcc_len, kCMBlockBufferAssureMemoryNowFlag, &block);
    if (st != noErr) { free(avcc); return -4; }

    st = CMBlockBufferReplaceDataBytes(avcc, block, 0, avcc_len);
    free(avcc);
    if (st != noErr) { CFRelease(block); return -5; }

    /* 3) 建 CMSampleBuffer */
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
    OSStatus rc = VTDecompressionSessionDecodeFrame(g_session, sample, flags, NULL, &out_flags);
    CFRelease(sample);

    if (rc != noErr) {
        os_log(OS_LOG_DEFAULT, "[lzkj] VTDecodeFrame 失败 rc=%d", (int)rc);
        return -7;
    }
    return 0;
}

void vtb_decoder_free(void) {
    destroy_session();
    vcam_buffer_free();
}
