/*
 * audio_inject.h —— USB 音频注入（把电脑素材/麦克风的声音喂进抖音）
 *
 * 背景（v36 修正）：
 *   v33 假设抖音走 AVAudioEngine → inputNode installTapOnBus，
 *   实测开播时该 hook 一次都没被调用（抖音没用 AVAudioEngine tap）。
 *   抖音直播采集音频直接用 AudioUnit（AwemeCore 里 AudioUnit 引用 201 处），
 *   所有采集路径最终都经过 C 函数 AudioUnitRender。
 *
 *   所以主路径改成 hook AudioUnitRender：
 *      抖音调 AudioUnitRender(unit, ..., bus=1(输入), frames, ioData)
 *      → 我们先让系统正常采（保住 AEC/会话），再在返回的 ioData 里
 *        用 USB PCM 覆盖采样 → 抖音拿到的就是我们的声音
 *   与视频侧"写像素进相机 buffer"完全同一哲学：不伪造对象，只换内容。
 *
 * 回落：开关关 / USB 断流 → 不动 ioData，即真麦克风。
 */
#pragma once
#include <stdint.h>
#include <stddef.h>

/* 安装音频注入 hook（幂等） */
void lzkj_audio_init(void);

/* USB 收到的 48kHz 双声道 S16LE PCM（10ms=19200 字节）写入环形缓冲 */
void lzkj_audio_push(const uint8_t *pcm, size_t len);

/* 三档声音模式（对应四海「本地视频声音」页的三个选项） */
#define LZKJ_AUDIO_MODE_MIC  0   /* 仅手机麦克风：完全不碰采集数据 */
#define LZKJ_AUDIO_MODE_SRC  1   /* 仅素材原声：用素材 PCM 覆盖 */
#define LZKJ_AUDIO_MODE_MIX  2   /* 素材 + 麦克风：相加，人声出现时素材自动闪避 */

void lzkj_audio_set_mode(int mode);
int  lzkj_audio_get_mode(void);

/* 人声闪避：说话时素材音量降到 pct%（默认 10），仅 MIX 模式生效 */
void lzkj_audio_set_duck_pct(int pct);
int  lzkj_audio_get_duck_pct(void);

/* 素材静音（只静素材，麦克风不受影响；与「仅麦克风」模式不同） */
void lzkj_audio_set_mute(int on);
int  lzkj_audio_get_mute(void);

/* 兼容旧接口：等价于 set_mode(on ? SRC : MIC) */
void lzkj_audio_set_enabled(int on);
int  lzkj_audio_get_enabled(void);

/* 命中路径 */
#define LZKJ_AUDIO_PATH_NONE      0
#define LZKJ_AUDIO_PATH_TAP       1   /* AVAudioEngine inputNode tap */
#define LZKJ_AUDIO_PATH_AUDIOUNIT 2   /* AudioUnitRender（直播主路径） */
#define LZKJ_AUDIO_PATH_CAPTURE   3   /* AVCaptureAudioDataOutput */

typedef struct {
    uint64_t packets;      /* 收到的音频包数 */
    uint64_t frames_in;    /* 写入环形缓冲的帧数（48k） */
    uint64_t frames_out;   /* 注入给抖音的帧数（按抖音采样率） */
    uint64_t underrun;     /* 数据不足，回落真麦次数 */
    uint64_t overflow;     /* 环形缓冲溢出（丢旧数据）次数 */

    int enabled;
    int mode;              /* LZKJ_AUDIO_MODE_* */
    int duck_pct;          /* 闪避目标音量百分比 */
    int duck_gain_pct;     /* 当前实际素材增益（实时，能看到闪避在动） */
    int mute;              /* 素材静音 */
    int tap_hooked;        /* installTapOnBus 是否 hook 成功 */
    int tap_calls;         /* 抖音装 tap 的次数 */
    int cap_audio_seen;    /* AVCaptureAudioDataOutput 走到的次数（诊断） */

    /* --- v36 AudioUnit 路径 --- */
    int      au_hooked;    /* AudioUnitRender 是否重绑成功 */
    int      au_slots;     /* 重绑到的槽位数量 */
    uint64_t au_calls;     /* AudioUnitRender 被调用总次数 */
    uint64_t au_input;     /* 判定为「输入采集」的次数 */
    uint64_t au_filled;    /* 实际写入 USB 声音的次数 */
    uint32_t au_rate;      /* 采集采样率 */
    uint32_t au_ch;        /* 采集声道数 */
    uint32_t au_subtype;   /* AudioUnit 子类型（RemoteIO/VPIO/…） */
    int      path;         /* 当前命中路径 LZKJ_AUDIO_PATH_* */
} lzkj_audio_stats_t;

void lzkj_audio_get_stats(lzkj_audio_stats_t *out);
