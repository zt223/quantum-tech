/*
 * audio_inject.m —— 把 USB 音频注入抖音的麦克风链路
 *
 * 思路（不改硬件、不改音频会话）：
 *   抖音采集麦克风走 AVAudioEngine → AVAudioInputNode → installTapOnBus:
 *   我们 hook installTapOnBus，把抖音自己的 block 包一层：
 *     tap 回调 → 我们先用自己的 PCM 覆盖 buffer 的采样 → 再调抖音原 block
 *   于是回声消除 / 重采样 / 音频会话 / 通道布局全是抖音原生的，
 *   只有"声音内容"被换掉。这和视频侧"写像素进相机 buffer"是同一个哲学。
 *
 * 回落策略：
 *   1) 面板关掉开关 → 直接不动 buffer（真麦克风）
 *   2) 开关开着但 USB 音频断流 → 环形缓冲不足，本帧不动 buffer（真麦克风）
 *   所以永远不会出现"静音"这种最难受的状态。
 */
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#include <os/log.h>
#include <stdatomic.h>
#include <string.h>
#include "substrate.h"
#include "audio_inject.h"

#define SRC_RATE     48000
#define RING_FRAMES  (SRC_RATE * 2)      /* 2 秒缓冲，够吸收 USB 抖动 */

static int16_t g_ring[RING_FRAMES * 2];  /* 交织立体声 */

static atomic_ullong g_head;             /* 累计写入帧数 */
static atomic_ullong g_tail;             /* 累计读出帧数 */
static atomic_int    g_enabled;          /* 1=USB 声音 0=真麦克风 */
static atomic_long   g_packets, g_frames_in, g_frames_out, g_underrun, g_overflow;
static atomic_int    g_tap_calls, g_cap_seen;
static int           g_tap_hooked = 0;

/* ---------------- 环形缓冲 ---------------- */

void lzkj_audio_push(const uint8_t *pcm, size_t len) {
    if (!pcm || len < 4) return;

    size_t frames = len / 4;             /* 2ch × s16 */
    if (frames > RING_FRAMES) {
        pcm += (frames - RING_FRAMES) * 4;
        frames = RING_FRAMES;
    }

    uint64_t h = atomic_load_explicit(&g_head, memory_order_relaxed);
    uint64_t t = atomic_load_explicit(&g_tail, memory_order_relaxed);
    if (h - t + frames > RING_FRAMES) {
        /* 溢出：丢最旧的，保证播放的是最新声音 */
        uint64_t nt = h + frames - RING_FRAMES;
        atomic_store_explicit(&g_tail, nt, memory_order_release);
        atomic_fetch_add(&g_overflow, 1);
    }

    const int16_t *src = (const int16_t *)pcm;
    for (size_t i = 0; i < frames; i++) {
        size_t idx = (size_t)((h + i) % RING_FRAMES);
        g_ring[idx * 2]     = src[i * 2];
        g_ring[idx * 2 + 1] = src[i * 2 + 1];
    }
    atomic_store_explicit(&g_head, h + frames, memory_order_release);

    atomic_fetch_add(&g_packets, 1);
    atomic_fetch_add(&g_frames_in, (long)frames);
}

/* ---------------- 往抖音的 buffer 里写样本 ---------------- */

static int lzkj_fill_pcm_buffer(AVAudioPCMBuffer *buf) {
    if (!buf) return 0;
    if (!atomic_load_explicit(&g_enabled, memory_order_relaxed)) return 0;

    AVAudioFormat *fmt = buf.format;
    if (!fmt) return 0;

    AVAudioFrameCount n = buf.frameLength;
    if (n == 0) return 0;

    double sr = fmt.sampleRate;
    if (sr < 8000.0 || sr > 192000.0) return 0;

    unsigned ch = fmt.channelCount;
    if (ch == 0) return 0;

    float  *f0 = buf.floatChannelData  ? buf.floatChannelData[0]  : NULL;
    int16_t *s0 = buf.int16ChannelData ? buf.int16ChannelData[0] : NULL;
    if (!f0 && !s0) return 0;

    double   step = (double)SRC_RATE / sr;
    uint64_t need = (uint64_t)((double)n * step) + 2;

    uint64_t t = atomic_load_explicit(&g_tail, memory_order_relaxed);
    uint64_t h = atomic_load_explicit(&g_head, memory_order_acquire);
    if (h - t < need) {
        /* USB 没声音 / 断流 → 这一帧保留真麦克风 */
        atomic_fetch_add(&g_underrun, 1);
        return 0;
    }

    int interleaved = fmt.isInterleaved ? 1 : 0;
    double pos = 0.0;

    for (AVAudioFrameCount i = 0; i < n; i++) {
        uint64_t i0 = t + (uint64_t)pos;
        double   fr = pos - (double)(uint64_t)pos;
        size_t a = (size_t)(i0 % RING_FRAMES);
        size_t b = (size_t)((i0 + 1) % RING_FRAMES);

        float l = (float)((g_ring[a * 2]     * (1.0 - fr) + g_ring[b * 2]     * fr) / 32768.0);
        float r = (float)((g_ring[a * 2 + 1] * (1.0 - fr) + g_ring[b * 2 + 1] * fr) / 32768.0);
        float m = (l + r) * 0.5f;

        if (f0) {
            if (interleaved) {
                float *d = f0 + (size_t)i * ch;
                if (ch == 1) {
                    d[0] = m;
                } else {
                    d[0] = l;
                    d[1] = r;
                    for (unsigned c = 2; c < ch; c++) d[c] = m;
                }
            } else {
                f0[i] = l;
                if (ch > 1) buf.floatChannelData[1][i] = r;
                for (unsigned c = 2; c < ch; c++) buf.floatChannelData[c][i] = m;
            }
        } else {
            int16_t sl = (int16_t)(l * 32767.0f);
            int16_t sr_ = (int16_t)(r * 32767.0f);
            int16_t sm = (int16_t)(m * 32767.0f);
            if (interleaved) {
                int16_t *d = s0 + (size_t)i * ch;
                if (ch == 1) {
                    d[0] = sm;
                } else {
                    d[0] = sl;
                    d[1] = sr_;
                    for (unsigned c = 2; c < ch; c++) d[c] = sm;
                }
            } else {
                s0[i] = sl;
                if (ch > 1) buf.int16ChannelData[1][i] = sr_;
                for (unsigned c = 2; c < ch; c++) buf.int16ChannelData[c][i] = sm;
            }
        }

        pos += step;
    }

    atomic_store_explicit(&g_tail, t + (uint64_t)pos, memory_order_release);
    atomic_fetch_add(&g_frames_out, (long)n);
    return 1;
}

/* ---------------- hook：installTapOnBus ---------------- */

static IMP g_orig_installTap = NULL;

static void lzkj_repl_installTap(id self, SEL _cmd, AVAudioNodeBus bus,
                                 AVAudioFrameCount bufSize, AVAudioFormat *fmt,
                                 void (^block)(AVAudioPCMBuffer *, AVAudioTime *)) {
    atomic_fetch_add(&g_tap_calls, 1);
    os_log(OS_LOG_DEFAULT,
           "[lzkj][audio] 🎧 抖音在 inputNode 装 tap: bus=%u %gHz ch=%u inter=%d",
           (unsigned)bus, fmt ? fmt.sampleRate : 0.0,
           fmt ? fmt.channelCount : 0, fmt ? (int)fmt.isInterleaved : -1);

    void (^wrapped)(AVAudioPCMBuffer *, AVAudioTime *) = ^(AVAudioPCMBuffer *b, AVAudioTime *w) {
        lzkj_fill_pcm_buffer(b);
        if (block) block(b, w);
    };

    typedef void (*Fn)(id, SEL, AVAudioNodeBus, AVAudioFrameCount, AVAudioFormat *,
                       void (^)(AVAudioPCMBuffer *, AVAudioTime *));
    ((Fn)g_orig_installTap)(self, _cmd, bus, bufSize, fmt, wrapped);
}

/* ---------------- 诊断 hook：AVCaptureAudioDataOutput ---------------- */

static IMP g_orig_capSetDelegate = NULL;

static void lzkj_repl_capSetDelegate(id self, SEL _cmd, id delegate, dispatch_queue_t q) {
    atomic_fetch_add(&g_cap_seen, 1);
    os_log(OS_LOG_DEFAULT,
           "[lzkj][audio] ⚠️ 抖音也在用 AVCaptureAudioDataOutput，delegate=%{public}s",
           delegate ? class_getName(object_getClass(delegate)) : "nil");
    typedef void (*Fn)(id, SEL, id, dispatch_queue_t);
    ((Fn)g_orig_capSetDelegate)(self, _cmd, delegate, q);
}

/* ---------------- 初始化 ---------------- */

void lzkj_audio_init(void) {
    static int done = 0;
    if (done) return;
    done = 1;

    atomic_store(&g_enabled, 1);   /* 默认：有 USB 声音就用，没有自动回落真麦 */

    Class inNode = objc_getClass("AVAudioInputNode");
    if (inNode) {
        SEL s = @selector(installTapOnBus:bufferSize:format:block:);
        BOOL ok = MSHookMessageEx(inNode, s, (IMP)lzkj_repl_installTap, &g_orig_installTap);
        g_tap_hooked = (ok && g_orig_installTap) ? 1 : 0;
        os_log(OS_LOG_DEFAULT, "[lzkj][audio] installTapOnBus hook ok=%d orig=%p",
               g_tap_hooked, g_orig_installTap);
    } else {
        os_log(OS_LOG_DEFAULT, "[lzkj][audio] ⚠️ 找不到 AVAudioInputNode 类");
    }

    Class capOut = objc_getClass("AVCaptureAudioDataOutput");
    if (capOut) {
        SEL s = @selector(setSampleBufferDelegate:queue:);
        MSHookMessageEx(capOut, s, (IMP)lzkj_repl_capSetDelegate, &g_orig_capSetDelegate);
    }
}

void lzkj_audio_set_enabled(int on) {
    atomic_store(&g_enabled, on ? 1 : 0);
    os_log(OS_LOG_DEFAULT, "[lzkj][panel] 声音来源 → %{public}s", on ? "USB（素材）" : "真麦克风");
}

int lzkj_audio_get_enabled(void) { return atomic_load(&g_enabled); }

void lzkj_audio_get_stats(lzkj_audio_stats_t *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->packets       = (uint64_t)atomic_load(&g_packets);
    out->frames_in     = (uint64_t)atomic_load(&g_frames_in);
    out->frames_out    = (uint64_t)atomic_load(&g_frames_out);
    out->underrun      = (uint64_t)atomic_load(&g_underrun);
    out->overflow      = (uint64_t)atomic_load(&g_overflow);
    out->enabled       = atomic_load(&g_enabled);
    out->tap_hooked    = g_tap_hooked;
    out->tap_calls     = atomic_load(&g_tap_calls);
    out->cap_audio_seen = atomic_load(&g_cap_seen);
}
