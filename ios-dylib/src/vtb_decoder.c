#include "vtb_decoder.h"
#include "vcam_buffer.h"
#include <VideoToolbox/VideoToolbox.h>
#include <CoreMedia/CoreMedia.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

static VTDecompressionSessionRef g_session = NULL;
static int g_width  = 0;
static int g_height = 0;

/* ------- AVCC 转换 ------- */

// 把 Annex-B H.264 流转换成 AVCC 格式（每个 NAL 前加 4 字节大端长度）
// 同时自动提取 SPS/PPS 用于创建 CMFormatDescription
static int h264_to_avcc(
    const uint8_t *au, size_t au_len,
    CFMutableDataRef *avcc_out,
    CFDataRef *sps_out, CFDataRef *pps_out
) {
    CFMutableDataRef avcc = CFDataCreateMutable(kCFAllocatorDefault, au_len + 64);
    CFMutableDataRef sps  = CFDataCreateMutable(kCFAllocatorDefault, 64);
    CFMutableDataRef pps  = CFDataCreateMutable(kCFAllocatorDefault, 64);

    size_t i = 0;
    while (i < au_len) {
        // 找 start code
        size_t sc_off = i, sc_len = 0;
        if (au[i] == 0 && au[i + 1] == 0 && au[i + 2] == 0 && au[i + 3] == 1) { sc_len = 4; }
        else if (au[i] == 0 && au[i + 1] == 0 && au[i + 2] == 1)              { sc_len = 3; }
        else { i++; continue; }

        i += sc_len;
        uint8_t nal_type = au[i] & 0x1F;

        // 下一个 start code 或 EOF
        size_t next = i;
        while (next < au_len) {
            if (au[next] == 0 && next + 2 < au_len) {
                if ((au[next+1]==0 && au[next+2]==1) ||
                    (au[next+1]==0 && au[next+2]==0 && next+3<au_len && au[next+3]==1)) break;
            }
            next++;
        }
        size_t nal_len = next - i;

        // AVCC: 4 字节大端长度 + NAL data
        uint8_t len_bytes[4];
        len_bytes[0] = (nal_len >> 24) & 0xFF;
        len_bytes[1] = (nal_len >> 16) & 0xFF;
        len_bytes[2] = (nal_len >> 8)  & 0xFF;
        len_bytes[3] =  nal_len        & 0xFF;
        CFDataAppendBytes(avcc, len_bytes, 4);
        CFDataAppendBytes(avcc, au + i, nal_len);

        // 缓存 SPS/PPS
        if (nal_type == 7) CFDataAppendBytes(sps, au + i, nal_len);
        if (nal_type == 8) CFDataAppendBytes(pps, au + i, nal_len);

        i = next;
    }

    *avcc_out = avcc;
    *sps_out  = CFDataGetLength(sps) > 0 ? CFRetain(sps) : NULL;
    *pps_out  = CFDataGetLength(pps) > 0 ? CFRetain(pps) : NULL;
    CFRelease(sps);
    CFRelease(pps);
    return 0;
}

/* ------- 解码回调 ------- */

static void vtb_decompression_callback(
    void *sourceFrameRefCon,
    OSStatus status,
    VTDecodeInfoFlags infoFlags,
    CVImageBufferRef imageBuffer,
    CMTime presentationTimeStamp,
    CMTime presentationDuration
) {
    (void)sourceFrameRefCon; (void)infoFlags; (void)presentationDuration;
    if (status != noErr || !imageBuffer) return;
    // 取 CVPixelBuffer 里的 PTS
    uint64_t pts_us = (uint64_t)(CMTimeGetSeconds(presentationTimeStamp) * 1000000.0);
    vcam_buffer_push(imageBuffer, pts_us);
}

/* ------- 公开 API ------- */

int vtb_decoder_init(void) {
    vcam_buffer_init(4);  // 最多缓存 4 帧
    return 0;
}

int vtb_decoder_feed(const uint8_t *au, size_t au_len, uint64_t pts_us) {
    if (au_len < 4) return -1;

    CFMutableDataRef avcc = NULL;
    CFDataRef sps = NULL, pps = NULL;
    h264_to_avcc(au, au_len, &avcc, &sps, &pps);
    if (!avcc) return -2;

    // 需要时创建 session
    if (!g_session && sps && pps) {
        // 从 SPS 解析宽高
        size_t sps_len = CFDataGetLength(sps);
        const uint8_t *sps_bytes = CFDataGetBytePtr(sps);
        // SPS 解析比较复杂，简单做法：VT 会自动探测
        // 先按默认尺寸创建，后面 VT 会输出正确尺寸

        CMVideoDimensions dims = { 640, 360 };  // 兜底
        CFStringRef codec_type = kCMVideoCodecType_H264;

        // CMFormatDescriptionCreate (iOS 8+)
        // 简化：用 VTDecompressionSessionCreate 时传 NULL formatDescription，让 VT 自动探测
        VTDecompressionOutputCallbackRecord cb;
        cb.decompressionOutputCallback = vtb_decompression_callback;
        cb.decompressionOutputRefCon  = NULL;

        CFDictionaryRef attrs = CFDictionaryCreate(
            kCFAllocatorDefault,
            (const void *[]){ kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferIOSurfacePropertiesKey },
            (const void *[]){
                CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &(int){ kCVPixelFormatType_420YpCbCr8BiPlanarFullRange }),
                CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)
            },
            2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
        );

        OSStatus st = VTDecompressionSessionCreate(
            kCFAllocatorDefault,
            NULL,   // formatDescription - VT 自动探测
            NULL,   // decoderSpecification
            attrs,
            &cb,
            &g_session
        );
        CFRelease(attrs);
        CFRelease(codec_type);
        fprintf(stderr, "[lzkj] VT session created: err=%d\n", (int)st);
        if (st != noErr) {
            CFRelease(avcc); if (sps) CFRelease(sps); if (pps) CFRelease(pps);
            return -3;
        }
    }

    if (!g_session) {
        // 还没有 SPS/PPS，跳过
        CFRelease(avcc); if (sps) CFRelease(sps); if (pps) CFRelease(pps);
        return 0;
    }

    // 创建 CMSampleBuffer
    CMBlockBufferRef block = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault, (void *)CFDataGetBytePtr(avcc), CFDataGetLength(avcc),
        kCFAllocatorNull, NULL, 0, CFDataGetLength(avcc), 0, &block);
    if (st != noErr) { CFRelease(avcc); return -4; }

    CMFormatDescriptionRef fmt_desc = NULL;
    // 从 SPS/PPS 创建 CMFormatDescription（VT session 已有，但给 sample buffer 还需要）
    if (sps && pps) {
        const uint8_t *ptrs[2] = { CFDataGetBytePtr(sps), CFDataGetBytePtr(pps) };
        size_t lens[2] = { CFDataGetLength(sps), CFDataGetLength(pps) };
        CMVideoFormatDescriptionCreateFromH264ParameterSets(
            kCFAllocatorDefault, 2, ptrs, lens, 4, &fmt_desc);
    }

    CMSampleBufferRef sample = NULL;
    CMTime pts = CMTimeMake(pts_us, 1000000);
    CMSampleTimingInfo timing = { CMTimeMake(1, 30), pts, pts };
    CMSampleBufferCreateReady(
        kCFAllocatorDefault, block, fmt_desc, 1, 1, &timing, 0, NULL, &sample);

    if (sample) {
        VTDecodeFrameFlags flags = kVTDecodeFrame_DoNotOutputFrame == 0 ? 0 : 0;
        OSStatus rc = VTDecompressionSessionDecodeFrame(g_session, sample, flags, NULL, NULL);
        if (rc != noErr) fprintf(stderr, "[lzkj] VT decode err: %d\n", (int)rc);
        CFRelease(sample);
    }

    CFRelease(block);
    if (fmt_desc) CFRelease(fmt_desc);
    CFRelease(avcc);
    if (sps) CFRelease(sps);
    if (pps) CFRelease(pps);
    return 0;
}

void vtb_decoder_free(void) {
    if (g_session) {
        VTDecompressionSessionInvalidate(g_session);
        CFRelease(g_session);
        g_session = NULL;
    }
    vcam_buffer_free();
}
