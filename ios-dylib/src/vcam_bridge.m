/*
 * vcam_bridge.m —— dylib 入口
 *
 * v25 修正：
 *   删掉 __attribute__((constructor))！原版 VCam 也没有 constructor！
 *   原版靠 LoadControl dlopen + dlsym(VCamLocalVideoV2LoadMarker) 手动触发初始化。
 *   我们靠 LC_LOAD_DYLIB 直接加载 → ObjC +load 自动触发（runtime 保证），
 *   然后 +load 里调 VCamLocalVideoV2LoadMarker（和原版手动调等价）。
 *
 *   为什么去掉 constructor？
 *   - constructor 在 dyld load 阶段执行，进程还在初始化，socket bind / VT init 可能有阻塞风险
 *   - v24 crash 是 SIGKILL（watchdog kill），就是 constructor 里可能卡了主线程
 *   - +load 在所有 dylib 加载完后触发，此时 Foundation 等框架都 ready，安全！
 */
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include <os/log.h>
#include "hjud.h"
#include "usb_direct.h"
#include "vtb_decoder.h"
#include "vcam_buffer.h"
#include "panel_ui.h"
#include "audio_inject.h"
#include "album_player.h"

extern void lzkj_hook_install(void);

/* ===== 面板「暂停接收」开关 ===== */
static volatile int g_paused = 0;

int  lzkj_receive_is_paused(void) { return g_paused; }
void lzkj_receive_set_paused(int p) {
    g_paused = p ? 1 : 0;
    os_log(OS_LOG_DEFAULT, "[lzkj][panel] %{public}s", p ? "暂停接收" : "继续接收");
}

static void on_frame(const hjud_frame_t *frame, void *userdata) {
    (void)userdata;
    if (!frame) return;
    if (g_paused) return;   /* 暂停期间只维持心跳，不喂解码器 */
    switch (frame->type) {
        case HJUD_VIDEO:
            if (frame->payload_len > 0 && frame->payload_len <= HJUD_MAX_VIDEO) {
                vtb_decoder_feed(frame->payload, frame->payload_len, frame->pts_us);
            }
            break;
        case HJUD_AUDIO:
            /* 48kHz 双声道 S16LE，10ms 一包；写进环形缓冲，由 audio_inject
             * 在抖音的 AVAudioInputNode tap 回调里覆盖采样（关掉开关就自动回落真麦） */
            if (frame->payload_len > 0 && frame->payload_len <= HJUD_MAX_AUDIO) {
                lzkj_audio_push(frame->payload, frame->payload_len);
            }
            break;
        default: break;
    }
}

/* ===== 面板开关用的服务控制 =====
 * 面板上关掉再打开要能真正重启监听（以前只能杀掉 App 重开）。
 * 关的时候必须连解码会话一起作废，否则下一次连接会复用被坏帧打坏的会话。
 */
int lzkj_usb_service_start(void) {
    vtb_decoder_init();
    return usb_direct_start(on_frame, NULL);
}

void lzkj_usb_service_stop(void) {
    usb_direct_stop();
    vtb_decoder_reset();
}

/* ===== 原版导出符号 —— LoadControl 通过 dlopen+dlsym 它们识别/初始化 VCam ===== */
__attribute__((visibility("default"), used))
int VCamLocalVideoV2 = 1;

__attribute__((visibility("default"), used))
int VCamLocalVideoV2ABIVersion = 326;

__attribute__((visibility("default"), used))
const char VCamLocalVideoV2BuildInfo[] =
    "VCam local-video v3.8.26; iOS 14+; USB Direct (lzkj)";

/*
 * VCamLocalVideoV2LoadMarker —— 原版 LoadControl 通过 dlsym 调这个
 * 现在我们直接 LC_LOAD_DYLIB 加载，不靠 LoadControl，
 * 所以 +load 里直接调这个函数做所有初始化
 */
__attribute__((visibility("default"), used))
void VCamLocalVideoV2LoadMarker(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        os_log(OS_LOG_DEFAULT, "[lzkj] ===== VCamLocalVideoV2LoadMarker 触发 =====");

        /* 1. USB 直连监听 —— 纯 C socket */
        vtb_decoder_init();
        if (usb_direct_start(on_frame, NULL) == 0) {
            os_log(OS_LOG_DEFAULT, "[lzkj] USB 直连监听 127.0.0.1:%d", HJUD_PORT);
        } else {
            os_log(OS_LOG_DEFAULT, "[lzkj] USB 直连监听失败（可能已在运行）");
        }

        /* 2. hook 安装 —— ObjC runtime 操作，此时一定 safe */
        lzkj_hook_install();

        /* 2.5 音频注入 hook（AudioUnitRender / tap） */
        lzkj_audio_init();

        /* 2.6 本地播放（相册选视频 → 手机自己解码，不需要电脑） */
        lzkj_album_init();

        /* 3. 手机端面板（参照四海）—— 延后 1s，等宿主 App 的 UI 起来再挂窗口 */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            lzkj_panel_install();
        });

        os_log(OS_LOG_DEFAULT, "[lzkj] ===== 初始化完毕 =====");
    });
}

/* ===== +load —— ObjC runtime 自动触发 =====
 * 原版靠 LoadControl constructor 手动 dlopen VCam → dlsym LoadMarker 触发初始化。
 * 我们靠 LC_LOAD_DYLIB 直接加载 dylib → ObjC runtime 自动调 +load → +load 里
 * 直接调 LoadMarker 触发初始化（和原版手动调等价）。
 *
 * +load 执行时机：dyld 加载完所有依赖 dylib 后，按类在 Mach-O 中的顺序调 +load。
 * 此时 Foundation/AVFoundation 等框架全部 ready，ObjC runtime fully initialized！
 * 不会死锁（之前 constructor 里 ObjC runtime lock 死锁的根因就是这个！）
 */
@interface LZKJLoadHookTrigger : NSObject
@end

@implementation LZKJLoadHookTrigger
+ (void)load {
    os_log(OS_LOG_DEFAULT, "[lzkj] ===== +load 被调用 =====");
    VCamLocalVideoV2LoadMarker();
}
@end

/* ===== destructor ===== */
__attribute__((destructor))
static void lzkj_dylib_fini(void) {
    usb_direct_stop();
    vtb_decoder_free();
}
