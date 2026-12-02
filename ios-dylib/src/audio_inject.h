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

/* 面板开关：1=USB 声音，0=真麦克风 */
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
