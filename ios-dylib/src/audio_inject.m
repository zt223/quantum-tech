/*
 * audio_inject.m —— 把 USB 音频注入抖音的麦克风链路
 *
 * v33 的教训：
 *   假设抖音走 AVAudioEngine → inputNode installTapOnBus，实测开播时
 *   该 hook 一次都没被调用。抖音直播采集音频直接用 AudioUnit。
 *
 * v36 主路径：hook C 函数 AudioUnitRender
 *   抖音（或它内嵌的 RTC）采集麦克风时一定会调
 *     AudioUnitRender(unit, flags, ts, bus=输入element, frames, ioData)
 *   我们先让原始函数正常跑（保住 AEC / 会话 / 权限流程），
 *   再在它填好的 ioData 里用 USB PCM 覆盖采样。
 *   抖音拿到的就是我们的声音，后续编码/推流/降噪全是它原生逻辑。
 *   和视频侧"写像素进相机自身 buffer 再投递原 sampleBuffer"完全同构。
 *
 * 回落：
 *   1) 面板关掉开关 → 不动 ioData（真麦克风）
 *   2) 开关开着但 USB 断流 → 环形缓冲不足，本帧不动（真麦克风）
 *   永不静音。
 */
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#include <os/log.h>
#include <stdatomic.h>
#include <string.h>
#include <time.h>
#include <dlfcn.h>
#include <math.h>
#include "substrate.h"
#include "mini_fishhook.h"
#include "audio_inject.h"

#define SRC_RATE     48000
#define RING_FRAMES  (SRC_RATE * 2)      /* 2 秒缓冲，够吸收 USB 抖动 */
#define TMP_MAX      8192                /* 单次 render 最大帧数 */

static int16_t g_ring[RING_FRAMES * 2];  /* 交织立体声 */

static atomic_ullong g_head;             /* 累计写入帧数 */
static atomic_ullong g_tail;             /* 累计读出帧数 */
static atomic_int    g_enabled;          /* 1=USB 声音 0=真麦克风 */
static atomic_long   g_packets, g_frames_in, g_frames_out, g_underrun, g_overflow;
static atomic_int    g_tap_calls, g_cap_seen, g_engine_starts;
static atomic_int    g_mode;             /* LZKJ_AUDIO_MODE_* */
static atomic_int    g_duck_pct = 10;    /* 闪避时素材音量百分比 */
static atomic_int    g_duck_gain_pct = 100; /* 当前实际素材增益（面板显示用） */
static atomic_int    g_mute;             /* 1 = 素材静音（麦克风不受影响） */
static float         g_duck_env = 1.0f;  /* 闪避增益包络（音频线程单线程访问） */

/* AudioUnit 路径统计 */
static atomic_long   g_au_calls, g_au_input, g_au_filled;
static atomic_int    g_au_rate, g_au_ch, g_au_subtype, g_path;
static int           g_tap_hooked = 0;
static int           g_au_hooked = 0;
static int           g_au_slots  = 0;
static int           g_diag_logged = 0;

/* 渲染用临时缓冲（音频线程单线程使用） */
static float g_tmpL[TMP_MAX];
static float g_tmpR[TMP_MAX];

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
        /* 溢出：丢最旧的，保证播的是最新声音 */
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

/*
 * 从环形缓冲取 n 帧并重采样到目标采样率，结果写进 g_tmpL / g_tmpR。
 * 返回 0 = 数据不够（调用方应保留真麦克风）。
 */
static int lzkj_render_frames(int n, double step) {
    if (n <= 0 || n > TMP_MAX) return 0;

    uint64_t need = (uint64_t)((double)n * step) + 2;
    uint64_t t = atomic_load_explicit(&g_tail, memory_order_relaxed);
    uint64_t h = atomic_load_explicit(&g_head, memory_order_acquire);
    if (h - t < need) {
        atomic_fetch_add(&g_underrun, 1);
        return 0;
    }

    double pos = 0.0;
    for (int i = 0; i < n; i++) {
        uint64_t i0 = t + (uint64_t)pos;
        double   fr = pos - (double)(uint64_t)pos;
        size_t   a  = (size_t)(i0 % RING_FRAMES);
        size_t   b  = (size_t)((i0 + 1) % RING_FRAMES);

        g_tmpL[i] = (float)((g_ring[a * 2]     * (1.0 - fr) + g_ring[b * 2]     * fr) / 32768.0);
        g_tmpR[i] = (float)((g_ring[a * 2 + 1] * (1.0 - fr) + g_ring[b * 2 + 1] * fr) / 32768.0);
        pos += step;
    }

    atomic_store_explicit(&g_tail, t + (uint64_t)pos, memory_order_release);
    return 1;
}

static inline float clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}
static inline int16_t clamp16(int32_t v) {
    return (int16_t)(v < -32768 ? -32768 : (v > 32767 ? 32767 : v));
}

/* 把 g_tmpL/R 写进交织或非交织的裸缓冲（float32 / int16 都支持）。
 *
 * gain : 素材音量（混合模式下被闪避压低）
 * mix  : 0 = 覆盖原缓冲（仅素材）；1 = 与原缓冲相加（素材 + 真麦克风）
 *        相加时先测能量再写，所以调用方必须在写之前测麦克风 RMS。 */
static void lzkj_write_raw(void *data, int frames, UInt32 ch, int isFloat, UInt32 bits,
                           int nonInterleaved, int bufIndex, float gain, int mix) {
    if (!data || frames <= 0) return;

    /* bufIndex: >=0 交织/多 buffer 下标；-1 表示"非交织但只有一路"→ 用 (L+R)/2 */
    int useRight = (nonInterleaved && bufIndex == 1);
    int useMono  = (bufIndex < 0) || (!nonInterleaved && ch <= 1);

    if (isFloat) {
        float *d = (float *)data;
        for (int i = 0; i < frames; i++) {
            float l = g_tmpL[i] * gain;
            float r = g_tmpR[i] * gain;
            float m = (l + r) * 0.5f;
            float v = useMono ? m : (useRight ? r : l);

            if (nonInterleaved || ch <= 1) {
                d[i] = mix ? clampf(d[i] + v, -1.0f, 1.0f) : v;
            } else {
                float *p = d + (size_t)i * ch;
                p[0] = mix ? clampf(p[0] + l, -1.0f, 1.0f) : l;
                if (ch > 1) p[1] = mix ? clampf(p[1] + r, -1.0f, 1.0f) : r;
                for (UInt32 c = 2; c < ch; c++) p[c] = mix ? clampf(p[c] + m, -1.0f, 1.0f) : m;
            }
        }
    } else if (bits == 16) {
        int16_t *d = (int16_t *)data;
        for (int i = 0; i < frames; i++) {
            int32_t l = (int32_t)(g_tmpL[i] * gain * 32767.0f);
            int32_t r = (int32_t)(g_tmpR[i] * gain * 32767.0f);
            int32_t m = (l + r) / 2;
            int32_t v = useMono ? m : (useRight ? r : l);

            if (nonInterleaved || ch <= 1) {
                d[i] = clamp16(mix ? (int32_t)d[i] + v : v);
            } else {
                int16_t *p = d + (size_t)i * ch;
                p[0] = clamp16(mix ? (int32_t)p[0] + l : l);
                if (ch > 1) p[1] = clamp16(mix ? (int32_t)p[1] + r : r);
                for (UInt32 c = 2; c < ch; c++) p[c] = clamp16(mix ? (int32_t)p[c] + m : m);
            }
        }
    }
    /* 其他位深（24/32 整数）罕见，直接不碰，保留真麦 */
}

/* ---------------- 人声闪避（ducking） ---------------- */

/* 测麦克风 RMS（0..1）。必须在写素材**之前**调用，写完数据就被混进去了。 */
static float lzkj_measure_rms(const AudioBufferList *ioData, UInt32 frames,
                              int isFloat, UInt32 bits) {
    (void)frames;
    double sum = 0.0;
    size_t cnt = 0;

    for (UInt32 bi = 0; bi < ioData->mNumberBuffers; bi++) {
        const AudioBuffer *ab = &ioData->mBuffers[bi];
        if (!ab->mData || ab->mDataByteSize == 0) continue;

        if (isFloat) {
            const float *p = (const float *)ab->mData;
            size_t n = ab->mDataByteSize / sizeof(float);
            for (size_t i = 0; i < n; i++) {
                double v = p[i];
                sum += v * v;
            }
            cnt += n;
        } else if (bits == 16) {
            const int16_t *p = (const int16_t *)ab->mData;
            size_t n = ab->mDataByteSize / sizeof(int16_t);
            for (size_t i = 0; i < n; i++) {
                double v = p[i] / 32768.0;
                sum += v * v;
            }
            cnt += n;
        }
    }
    if (cnt == 0) return 0.0f;
    return (float)sqrt(sum / (double)cnt);
}

/* 闪避增益包络。
 *   有人说话 → 素材压到 duck_pct%
 *   没人说话 → 素材回到 100%
 * attack 快（~30ms 压下去，不能让人声和素材打架），release 慢（~300ms 回涨，避免抽气感）。 */
#define DUCK_THRESHOLD  0.012f   /* ≈ -38 dBFS，低于此视为环境噪底 */
#define DUCK_ATTACK     0.35f
#define DUCK_RELEASE    0.03f

static float lzkj_duck_gain(float mic_rms, int duck_pct) {
    float floor_g = (float)duck_pct / 100.0f;
    if (floor_g < 0.0f) floor_g = 0.0f;
    if (floor_g > 1.0f) floor_g = 1.0f;

    float target = (mic_rms > DUCK_THRESHOLD) ? floor_g : 1.0f;
    float k = (target < g_duck_env) ? DUCK_ATTACK : DUCK_RELEASE;
    g_duck_env += (target - g_duck_env) * k;

    if (g_duck_env < floor_g) g_duck_env = floor_g;
    if (g_duck_env > 1.0f)   g_duck_env = 1.0f;
    return g_duck_env;
}

/* ---------------- 路径 1：AVAudioEngine tap ---------------- */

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

    double step = (double)SRC_RATE / sr;
    if (!lzkj_render_frames((int)n, step)) return 0;

    int interleaved = fmt.isInterleaved ? 1 : 0;
    float  *f0 = buf.floatChannelData  ? buf.floatChannelData[0]  : NULL;
    int16_t *s0 = buf.int16ChannelData ? buf.int16ChannelData[0] : NULL;

    if (f0) {
        if (interleaved) {
            lzkj_write_raw(f0, (int)n, ch, 1, 32, 0, 0, 1.0f, 0);
        } else {
            lzkj_write_raw(f0, (int)n, 1, 1, 32, 1, 0, 1.0f, 0);
            if (ch > 1 && buf.floatChannelData[1]) {
                lzkj_write_raw(buf.floatChannelData[1], (int)n, 1, 1, 32, 1, 1, 1.0f, 0);
            }
            for (unsigned c = 2; c < ch; c++) {
                if (buf.floatChannelData[c]) {
                    lzkj_write_raw(buf.floatChannelData[c], (int)n, 1, 1, 32, 1, 0, 1.0f, 0);
                }
            }
        }
    } else if (s0) {
        if (interleaved) {
            lzkj_write_raw(s0, (int)n, ch, 0, 16, 0, 0, 1.0f, 0);
        } else {
            lzkj_write_raw(s0, (int)n, 1, 0, 16, 1, 0, 1.0f, 0);
            if (ch > 1 && buf.int16ChannelData[1]) {
                lzkj_write_raw(buf.int16ChannelData[1], (int)n, 1, 0, 16, 1, 1, 1.0f, 0);
            }
        }
    } else {
        return 0;
    }

    atomic_fetch_add(&g_frames_out, (long)n);
    atomic_store(&g_path, LZKJ_AUDIO_PATH_TAP);
    return 1;
}

static IMP g_orig_installTap = NULL;

static void lzkj_repl_installTap(id self, SEL _cmd, AVAudioNodeBus bus,
                                 AVAudioFrameCount bufSize, AVAudioFormat *fmt,
                                 void (^block)(AVAudioPCMBuffer *, AVAudioTime *)) {
    atomic_fetch_add(&g_tap_calls, 1);
    os_log(OS_LOG_DEFAULT,
           "[lzkj][audio] 🎧 inputNode 装 tap: bus=%u %gHz ch=%u inter=%d",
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

/* ---------------- 路径 2：AudioUnitRender（直播主路径） ---------------- */

typedef OSStatus (*AURenderFn)(AudioUnit, AudioUnitRenderActionFlags *,
                              const AudioTimeStamp *, UInt32, UInt32, AudioBufferList *);
static AURenderFn g_orig_AURender = NULL;

/* 缓存 ASBD，避免音频线程每帧都查属性 */
static AudioUnit g_cached_unit = NULL;
static UInt32    g_cached_bus  = 0;
static AudioStreamBasicDescription g_cached_asbd;
static int g_cached_valid = 0;

static void lzkj_probe_unit(AudioUnit unit) {
    AudioComponent comp = AudioComponentInstanceGetComponent(unit);
    if (!comp) return;
    AudioComponentDescription cd;
    memset(&cd, 0, sizeof(cd));
    if (AudioComponentGetDescription(comp, &cd) == noErr) {
        atomic_store(&g_au_subtype, (int)cd.componentSubType);
    }
}

static OSStatus lzkj_repl_AURender(AudioUnit unit, AudioUnitRenderActionFlags *ioFlags,
                                   const AudioTimeStamp *ts, UInt32 bus,
                                   UInt32 frames, AudioBufferList *ioData) {
    OSStatus st = g_orig_AURender(unit, ioFlags, ts, bus, frames, ioData);

    atomic_fetch_add(&g_au_calls, 1);
    if (st != noErr || !ioData || frames == 0 || ioData->mNumberBuffers == 0) return st;
    if (bus == 0) return st;   /* element 0 是播放输出，绝不碰 */

    /* 三档模式：
     *   MIC  —— 仅手机麦克风，一点不碰
     *   SRC  —— 仅素材原声，覆盖
     *   MIX  —— 素材 + 麦克风，按人声闪避 */
    int mode = atomic_load_explicit(&g_mode, memory_order_relaxed);
    if (mode == LZKJ_AUDIO_MODE_MIC) return st;
    if (!atomic_load_explicit(&g_enabled, memory_order_relaxed)) return st;

    /* 取采集格式：先查 element 的 Output scope（用户侧实际拿到的格式） */
    AudioStreamBasicDescription asbd;
    int have = 0;

    if (g_cached_valid && g_cached_unit == unit && g_cached_bus == bus) {
        asbd = g_cached_asbd;
        have = 1;
    } else {
        UInt32 sz = sizeof(asbd);
        memset(&asbd, 0, sizeof(asbd));
        if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                 kAudioUnitScope_Output, bus, &asbd, &sz) == noErr) {
            have = 1;
        } else {
            sz = sizeof(asbd);
            if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                     kAudioUnitScope_Input, bus, &asbd, &sz) == noErr) {
                have = 1;
            }
        }
        if (have) {
            g_cached_unit  = unit;
            g_cached_bus   = bus;
            g_cached_asbd  = asbd;
            g_cached_valid = 1;
        }
    }
    if (!have) return st;

    if (asbd.mFormatID != kAudioFormatLinearPCM) return st;
    if (asbd.mSampleRate < 8000.0 || asbd.mSampleRate > 192000.0) return st;
    if (asbd.mChannelsPerFrame == 0 || asbd.mChannelsPerFrame > 8) return st;

    atomic_fetch_add(&g_au_input, 1);
    atomic_store(&g_au_rate, (int)asbd.mSampleRate);
    atomic_store(&g_au_ch, (int)asbd.mChannelsPerFrame);

    /* 第一次命中打详细诊断（只打一次，避免刷屏） */
    if (!g_diag_logged) {
        g_diag_logged = 1;
        lzkj_probe_unit(unit);
        os_log(OS_LOG_DEFAULT,
               "[lzkj][audio] 🎯 命中 AudioUnitRender 采集 bus=%u %gHz ch=%u float=%d nonInter=%d "
               "bits=%u bufs=%u subtype=%u",
               (unsigned)bus, asbd.mSampleRate, (unsigned)asbd.mChannelsPerFrame,
               (asbd.mFormatFlags & kAudioFormatFlagIsFloat) ? 1 : 0,
               (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 1 : 0,
               (unsigned)asbd.mBitsPerChannel, (unsigned)ioData->mNumberBuffers,
               (unsigned)atomic_load(&g_au_subtype));
    }

    int isFloat   = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) ? 1 : 0;
    int nonInter  = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 1 : 0;
    UInt32 bits   = asbd.mBitsPerChannel ? asbd.mBitsPerChannel : 32;
    if (!isFloat && bits != 16) return st;    /* 24/32 整数不碰 */

    double step = (double)SRC_RATE / asbd.mSampleRate;
    if (!lzkj_render_frames((int)frames, step)) return st;   /* 断流 → 保留真麦 */

    /* 混合模式：此刻 ioData 还是干净的麦克风数据，先测能量再写 */
    int   mix  = (mode == LZKJ_AUDIO_MODE_MIX);
    float gain = atomic_load_explicit(&g_mute, memory_order_relaxed) ? 0.0f : 1.0f;
    if (mix) {
        float rms = lzkj_measure_rms(ioData, frames, isFloat, bits);
        gain = lzkj_duck_gain(rms, atomic_load_explicit(&g_duck_pct, memory_order_relaxed));
        if (atomic_load_explicit(&g_mute, memory_order_relaxed)) gain = 0.0f;
        atomic_store(&g_duck_gain_pct, (int)(gain * 100.0f));
    }

    size_t bytesPerSample = bits / 8;
    int wrote = 0;

    for (UInt32 bi = 0; bi < ioData->mNumberBuffers; bi++) {
        AudioBuffer *ab = &ioData->mBuffers[bi];
        if (!ab->mData || ab->mDataByteSize == 0) continue;

        UInt32 ch = ab->mNumberChannels ? ab->mNumberChannels : 1;
        size_t need = (size_t)frames * ch * bytesPerSample;
        if (need > ab->mDataByteSize) continue;   /* 容量不符，宁可不写 */

        int idx = (nonInter && ioData->mNumberBuffers == 1) ? -1 : (int)bi;
        lzkj_write_raw(ab->mData, (int)frames, ch, isFloat, bits, nonInter, idx, gain, mix);
        wrote = 1;
    }

    if (wrote) {
        atomic_fetch_add(&g_frames_out, (long)frames);
        atomic_fetch_add(&g_au_filled, 1);
        atomic_store(&g_path, LZKJ_AUDIO_PATH_AUDIOUNIT);

        long filled = atomic_load(&g_au_filled);
        if ((filled % 3000) == 0) {
            os_log(OS_LOG_DEFAULT,
                   "[lzkj][audio] 🔉 注入中 #%ld %gHz ch=%u %u 帧/次 欠载=%ld",
                   filled, asbd.mSampleRate, (unsigned)asbd.mChannelsPerFrame,
                   (unsigned)frames, atomic_load(&g_underrun));
        }
    }
    return st;
}

/* ---------------- 诊断 hook ---------------- */

static IMP g_orig_capSetDelegate = NULL;

static void lzkj_repl_capSetDelegate(id self, SEL _cmd, id delegate, dispatch_queue_t q) {
    atomic_fetch_add(&g_cap_seen, 1);
    os_log(OS_LOG_DEFAULT,
           "[lzkj][audio] ⚠️ 抖音在用 AVCaptureAudioDataOutput，delegate=%{public}s",
           delegate ? class_getName(object_getClass(delegate)) : "nil");
    typedef void (*Fn)(id, SEL, id, dispatch_queue_t);
    ((Fn)g_orig_capSetDelegate)(self, _cmd, delegate, q);
}

static IMP g_orig_engineStart = NULL;

static BOOL lzkj_repl_engineStart(id self, SEL _cmd, NSError **err) {
    atomic_fetch_add(&g_engine_starts, 1);
    os_log(OS_LOG_DEFAULT, "[lzkj][audio] 🎬 AVAudioEngine startAndReturnError 被调用 #%d",
           atomic_load(&g_engine_starts));
    return ((BOOL (*)(id, SEL, NSError **))g_orig_engineStart)(self, _cmd, err);
}

/* ---------------- 初始化 ---------------- */

void lzkj_audio_init(void) {
    static int done = 0;
    if (done) return;
    done = 1;

    atomic_store(&g_enabled, 1);   /* 默认：有 USB 声音就用，没有自动回落真麦 */
    atomic_store(&g_mode, LZKJ_AUDIO_MODE_SRC);

    /* 1) AudioUnitRender —— 直播主路径 */
    g_orig_AURender = (AURenderFn)dlsym(RTLD_DEFAULT, "AudioUnitRender");
    if (g_orig_AURender) {
        g_au_slots = lzkj_rebind_symbol("AudioUnitRender", (void *)lzkj_repl_AURender,
                                        (void **)&g_orig_AURender);
        g_au_hooked = (g_au_slots > 0) ? 1 : 0;
        os_log(OS_LOG_DEFAULT,
               "[lzkj][audio] AudioUnitRender 重绑 slots=%d orig=%p hooked=%d",
               g_au_slots, (void *)g_orig_AURender, g_au_hooked);
    } else {
        os_log(OS_LOG_DEFAULT, "[lzkj][audio] ⚠️ dlsym 找不到 AudioUnitRender");
    }

    /* 2) AVAudioEngine tap —— 兜底（拍摄页可能是这条路） */
    Class inNode = objc_getClass("AVAudioInputNode");
    if (inNode) {
        SEL s = @selector(installTapOnBus:bufferSize:format:block:);
        BOOL ok = MSHookMessageEx(inNode, s, (IMP)lzkj_repl_installTap, &g_orig_installTap);
        g_tap_hooked = (ok && g_orig_installTap) ? 1 : 0;
        os_log(OS_LOG_DEFAULT, "[lzkj][audio] installTapOnBus hook ok=%d", g_tap_hooked);
    }

    /* 3) 诊断：AVAudioEngine 是否被用、AVCapture 音频是否被用 */
    Class engine = objc_getClass("AVAudioEngine");
    if (engine) {
        MSHookMessageEx(engine, @selector(startAndReturnError:),
                        (IMP)lzkj_repl_engineStart, &g_orig_engineStart);
    }

    Class capOut = objc_getClass("AVCaptureAudioDataOutput");
    if (capOut) {
        MSHookMessageEx(capOut, @selector(setSampleBufferDelegate:queue:),
                        (IMP)lzkj_repl_capSetDelegate, &g_orig_capSetDelegate);
    }
}

void lzkj_audio_set_enabled(int on) {
    lzkj_audio_set_mode(on ? LZKJ_AUDIO_MODE_SRC : LZKJ_AUDIO_MODE_MIC);
}

void lzkj_audio_set_mode(int mode) {
    if (mode < LZKJ_AUDIO_MODE_MIC || mode > LZKJ_AUDIO_MODE_MIX) mode = LZKJ_AUDIO_MODE_SRC;
    atomic_store(&g_mode, mode);
    atomic_store(&g_enabled, mode != LZKJ_AUDIO_MODE_MIC ? 1 : 0);
    g_duck_env = 1.0f;   /* 切模式时重置包络，避免残留增益 */
    os_log(OS_LOG_DEFAULT, "[lzkj][audio] 声音模式 → %s",
           mode == LZKJ_AUDIO_MODE_MIC ? "仅麦克风"
         : mode == LZKJ_AUDIO_MODE_SRC ? "仅素材原声" : "素材+麦克风(闪避)");
}

int lzkj_audio_get_mode(void) {
    return atomic_load(&g_mode);
}

void lzkj_audio_set_duck_pct(int pct) {
    if (pct < 0) pct = 0;
    if (pct > 100) pct = 100;
    atomic_store(&g_duck_pct, pct);
}

int lzkj_audio_get_duck_pct(void) {
    return atomic_load(&g_duck_pct);
}

void lzkj_audio_set_mute(int on) {
    atomic_store(&g_mute, on ? 1 : 0);
}

int lzkj_audio_get_mute(void) {
    return atomic_load(&g_mute);
}

int lzkj_audio_get_enabled(void) { return atomic_load(&g_enabled); }

void lzkj_audio_get_stats(lzkj_audio_stats_t *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->packets        = (uint64_t)atomic_load(&g_packets);
    out->frames_in      = (uint64_t)atomic_load(&g_frames_in);
    out->frames_out     = (uint64_t)atomic_load(&g_frames_out);
    out->underrun       = (uint64_t)atomic_load(&g_underrun);
    out->overflow       = (uint64_t)atomic_load(&g_overflow);
    out->enabled        = atomic_load(&g_enabled);
    out->mode           = atomic_load(&g_mode);
    out->duck_pct       = atomic_load(&g_duck_pct);
    out->duck_gain_pct  = atomic_load(&g_duck_gain_pct);
    out->mute           = atomic_load(&g_mute);
    out->tap_hooked     = g_tap_hooked;
    out->tap_calls      = atomic_load(&g_tap_calls);
    out->cap_audio_seen = atomic_load(&g_cap_seen);
    out->au_hooked      = g_au_hooked;
    out->au_slots       = g_au_slots;
    out->au_calls       = (uint64_t)atomic_load(&g_au_calls);
    out->au_input       = (uint64_t)atomic_load(&g_au_input);
    out->au_filled      = (uint64_t)atomic_load(&g_au_filled);
    out->au_rate        = (uint32_t)atomic_load(&g_au_rate);
    out->au_ch          = (uint32_t)atomic_load(&g_au_ch);
    out->au_subtype     = (uint32_t)atomic_load(&g_au_subtype);
    out->path           = atomic_load(&g_path);
}
