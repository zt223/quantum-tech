/*
 * album_player.h —— 手机本地播放（相册 / 文件），完全不依赖电脑
 *
 * 对应四海面板的「相册 / 文件」两个来源：
 *   四海靠 AVAssetReader 自己解码本地视频，解出的 CVPixelBuffer 直接进 vcam_buffer，
 *   音轨解成 48k/2ch/s16 PCM 进音频环形缓冲。全程不需要 PC、不需要 USB。
 *
 * 我们复用同一套消费端：
 *   视频 → vcam_buffer_push() → rtc_hook 的 didOutput 替换
 *   音频 → lzkj_audio_push()  → audio_inject 的 AudioUnitRender 覆盖
 * 所以只要往这两个缓冲里推数据，上屏/出声的链路与 USB 模式完全一致。
 *
 * 选文件用 PHPickerViewController：iOS 14+ 的进程外选择器，
 * **不需要** 在宿主 App 的 Info.plist 里声明 NSPhotoLibraryUsageDescription，
 * 也就不会因为抖音没声明相册权限而崩。
 */
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* 幂等初始化 */
void lzkj_album_init(void);

/* 弹相册选择器（PHPicker）。返回 1 = 选择器已弹出，0 = 无法弹出 */
int  lzkj_album_pick(void);

/* 直接播放某个文件路径（用于「文件」来源或调试） */
int  lzkj_album_play_path(const char *path);

/* 播放控制 */
void lzkj_album_play(void);
void lzkj_album_pause(void);
void lzkj_album_toggle(void);
void lzkj_album_restart(void);      /* 从头播放 */
void lzkj_album_stop(void);         /* 停止并清空 vcam_buffer */

/* 循环开关 */
void lzkj_album_set_loop(int on);
int  lzkj_album_get_loop(void);

/* 是否正在使用本地素材作为画面源（面板据此切换状态文案） */
int  lzkj_album_active(void);
int  lzkj_album_playing(void);

typedef struct {
    int      active;         /* 已加载素材 */
    int      playing;        /* 未暂停且在播 */
    int      loop;           /* 循环 */
    int      has_audio;      /* 素材带音轨 */
    int      width;
    int      height;
    double   fps;
    double   pos_sec;        /* 当前播放位置 */
    double   dur_sec;        /* 总时长 */
    uint64_t frames_out;     /* 已推给 vcam_buffer 的帧数 */
    uint64_t audio_packets;  /* 已推给音频环形缓冲的包数 */
    char     name[128];      /* 素材文件名（面板显示） */
} lzkj_album_stats_t;

void lzkj_album_get_stats(lzkj_album_stats_t *out);

#ifdef __cplusplus
}
#endif
