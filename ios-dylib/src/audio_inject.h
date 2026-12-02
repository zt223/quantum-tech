/*
 * audio_inject.h —— USB 音频注入（把电脑素材/麦克风的声音喂进抖音）
 *
 * 背景：
 *   抖音采集麦克风走的是 AVAudioEngine → inputNode（installTapOnBus），
 *   我们不去碰硬件，而是在 tap 的 block 拿到 AVAudioPCMBuffer 之后，
 *   用 USB 收到的 PCM 覆盖它的采样，再交给抖音自己的 block。
 *   所以回声消除、重采样链、音频会话全都是抖音原生的，我们只换"声音内容"。
 *
 * 开关：
 *   lzkj_audio_set_enabled(0) → 完全不动 buffer，抖音拿到真麦克风声音。
 *   USB 音频断流超过缓冲时长也自动回落到真麦克风（不会突然没声音）。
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

typedef struct {
    uint64_t packets;      /* 收到的音频包数 */
    uint64_t frames_in;    /* 写入环形缓冲的帧数（48k） */
    uint64_t frames_out;   /* 注入给抖音的帧数（按抖音采样率） */
    uint64_t underrun;     /* 数据不足，回落真麦次数 */
    uint64_t overflow;     /* 环形缓冲溢出（丢旧数据）次数 */
    int enabled;
    int tap_hooked;        /* installTapOnBus 是否 hook 成功 */
    int tap_calls;         /* 抖音装 tap 的次数 */
    int cap_audio_seen;    /* AVCaptureAudioDataOutput 走到的次数（诊断用） */
} lzkj_audio_stats_t;

void lzkj_audio_get_stats(lzkj_audio_stats_t *out);
