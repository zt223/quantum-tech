#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <PhotosUI/PhotosUI.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#include <os/log.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <unistd.h>
#include <math.h>

#include "album_player.h"
#include "vcam_buffer.h"
#include "audio_inject.h"

/* 本地素材涉及的 AVAsset 同步访问属性（duration / tracks）在 iOS 16 起标记 deprecated，
 * 但本地文件场景下它们仍然可靠且无需异步等待，这里统一静音这类警告。 */
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#define LOGF(fmt, ...) os_log(OS_LOG_DEFAULT, "[lzkj][album] " fmt, ##__VA_ARGS__)

#pragma mark - 全局状态

static AVAsset *g_asset = nil;                       /* g_asset_lock 保护 */
static pthread_mutex_t g_asset_lock = PTHREAD_MUTEX_INITIALIZER;

static atomic_int   g_gen      = 0;   /* 代数：切换素材/停止时 +1，旧线程自行退出 */
static atomic_int   g_playing  = 0;
static atomic_int   g_loop     = 1;
static atomic_int   g_active   = 0;   /* 已加载素材 */
static atomic_int   g_hasaudio = 0;
static atomic_int   g_w        = 0;
static atomic_int   g_h        = 0;
static atomic_int   g_fps100   = 3000;
static atomic_llong g_frames   = 0;
static atomic_llong g_apackets = 0;
static atomic_llong g_pos_us   = 0;
static atomic_llong g_dur_us   = 0;

/* 暂停累计时长（微秒）——节流靠它把时间基准往后推，恢复后不会疯狂追帧 */
static atomic_llong g_pause_acc   = 0;
static atomic_llong g_pause_start = 0;

static char g_name[128] = {0};

static inline int64_t now_us(void) {
    return (int64_t)(CACurrentMediaTime() * 1000000.0);
}

/* 当前代数下是否还该继续跑 */
static inline int still_alive(int mygen) {
    return atomic_load(&g_gen) == mygen;
}

#pragma mark - 选文件

static UIViewController *lzkj_top_vc(void) {
    UIWindow *win = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)sc).windows) {
                if (w.isKeyWindow) { win = w; break; }
            }
            if (win) break;
        }
    }
    if (!win) win = UIApplication.sharedApplication.keyWindow;
    UIViewController *vc = win.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

@interface LzkjAlbumPicker : NSObject <PHPickerViewControllerDelegate>
@end

static LzkjAlbumPicker *g_picker = nil;   /* 必须强引用，否则回调前就被释放 */

@implementation LzkjAlbumPicker

- (void)picker:(PHPickerViewController *)picker
    didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (results.count == 0) {
        LOGF("用户取消了选择");
        return;
    }
    NSItemProvider *ip = results.firstObject.itemProvider;
    if (![ip hasItemConformingToTypeIdentifier:@"public.movie"]) {
        LOGF("选中的不是视频文件");
        return;
    }
    /* 回调返回后系统会删掉 url 指向的临时文件，所以必须先拷出来 */
    [ip loadFileRepresentationForTypeIdentifier:@"public.movie"
                              completionHandler:^(NSURL *url, NSError *err) {
        if (!url) {
            LOGF("取视频文件失败: %s", err.localizedDescription.UTF8String);
            return;
        }
        NSString *dst = [NSTemporaryDirectory() stringByAppendingPathComponent:@"lzkj_album.mov"];
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:dst error:nil];
        NSError *cpErr = nil;
        if (![fm copyItemAtPath:url.path toPath:dst error:&cpErr]) {
            LOGF("拷贝视频失败: %s", cpErr.localizedDescription.UTF8String);
            return;
        }
        LOGF("相册已选: %s", dst.lastPathComponent.UTF8String);
        lzkj_album_play_path(dst.UTF8String);
    }];
}

@end

void lzkj_album_init(void) {
    static int done = 0;
    if (done) return;
    done = 1;
    g_picker = [[LzkjAlbumPicker alloc] init];
    LOGF("init");
}

int lzkj_album_pick(void) {
    lzkj_album_init();
    UIViewController *top = lzkj_top_vc();
    if (!top) { LOGF("找不到可用 VC，无法弹选择器"); return 0; }

    PHPickerConfiguration *cfg = [[PHPickerConfiguration alloc] init];
    cfg.filter = [PHPickerFilter videosFilter];
    cfg.selectionLimit = 1;
    PHPickerViewController *pk = [[PHPickerViewController alloc] initWithConfiguration:cfg];
    pk.delegate = g_picker;

    dispatch_async(dispatch_get_main_queue(), ^{
        [top presentViewController:pk animated:YES completion:nil];
    });
    return 1;
}

#pragma mark - 解码线程

/* 视频：解成 420v 直接进 vcam_buffer。
 * 用 VideoCompositionOutput 而不是 TrackOutput，是为了让 preferredTransform 生效 ——
 * 手机拍的竖屏视频像素数据本身是横的，靠 transform 标记方向；不处理会躺倒。 */
static void *album_video_thread(void *unused) {
    (void)unused;
    @autoreleasepool {
        const int mygen = atomic_load(&g_gen);

        pthread_mutex_lock(&g_asset_lock);
        AVAsset *asset = g_asset;
        pthread_mutex_unlock(&g_asset_lock);
        if (!asset) return NULL;

        NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
        if (tracks.count == 0) {
            LOGF("素材没有视频轨");
            return NULL;
        }

        AVMutableVideoComposition *vc =
            [AVMutableVideoComposition videoCompositionWithPropertiesOfAsset:asset];
        CGSize rs = vc.renderSize;
        if (rs.width <= 0 || rs.height <= 0) {
            rs = tracks.firstObject.naturalSize;
        }
        atomic_store(&g_w, (int)rs.width);
        atomic_store(&g_h, (int)rs.height);

        float fr = tracks.firstObject.nominalFrameRate;
        if (!(fr > 1.0f)) fr = 30.0f;
        atomic_store(&g_fps100, (int)(fr * 100));
        LOGF("视频轨 %dx%d @ %.2ffps", (int)rs.width, (int)rs.height, fr);

        NSDictionary *settings = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        };

        AVAssetReader *rd = nil;
        AVAssetReaderVideoCompositionOutput *out = nil;
        int64_t t0 = 0;          /* 本轮起播墙钟 */
        int64_t base_pts = -1;   /* 本轮首帧 pts，用来把绝对 pts 归零 */

        for (;;) {
            if (!still_alive(mygen)) break;

            if (!rd) {
                NSError *e = nil;
                rd = [AVAssetReader assetReaderWithAsset:asset error:&e];
                if (!rd) {
                    LOGF("视频 reader 创建失败: %s", e.localizedDescription.UTF8String);
                    break;
                }
                out = [[AVAssetReaderVideoCompositionOutput alloc]
                          initWithVideoTracks:tracks
                               videoSettings:settings];
                out.videoComposition = vc;
                out.alwaysCopiesSampleData = NO;
                if (![rd canAddOutput:out]) { LOGF("无法添加视频输出"); break; }
                [rd addOutput:out];
                if (![rd startReading]) {
                    LOGF("视频 startReading 失败: %s", rd.error.localizedDescription.UTF8String);
                    break;
                }
                t0 = 0;
                base_pts = -1;
                LOGF("开始播放（第 %d 轮）", (int)atomic_load(&g_frames) > 0 ? 2 : 1);
            }

            /* 暂停：不消费解码数据，只把时间基准冻结 */
            if (!atomic_load(&g_playing)) {
                if (atomic_load(&g_pause_start) == 0) atomic_store(&g_pause_start, now_us());
                usleep(15000);
                continue;
            }
            int64_t ps = atomic_load(&g_pause_start);
            if (ps != 0) {
                atomic_fetch_add(&g_pause_acc, now_us() - ps);
                atomic_store(&g_pause_start, (long long)0);
                t0 = 0; base_pts = -1;   /* 重新对齐时间基准，避免一次追一大段 */
            }

            CMSampleBufferRef sb = [out copyNextSampleBuffer];
            if (!sb) {
                /* 到头：循环则重建 reader 从头来，否则停 */
                [rd cancelReading];
                rd = nil;
                out = nil;
                if (!atomic_load(&g_loop)) {
                    LOGF("播放结束（未循环）");
                    atomic_store(&g_playing, 0);
                    break;
                }
                continue;
            }

            CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
            int64_t pts_us = (int64_t)(CMTimeGetSeconds(pts) * 1000000.0);

            if (base_pts < 0) {
                base_pts = pts_us;
                t0 = now_us();
            }
            int64_t target = t0 + (pts_us - base_pts) + atomic_load(&g_pause_acc);

            /* 按 pts 节流到真实时间：相册播放必须是 1x 速度，否则会一口气灌满缓冲 */
            for (;;) {
                if (!still_alive(mygen)) { CFRelease(sb); return NULL; }
                int64_t wait = target - now_us();
                if (wait <= 2000) break;
                if (!atomic_load(&g_playing)) break;
                usleep((useconds_t)((wait > 20000 ? 20000 : wait)));
            }
            if (!atomic_load(&g_playing)) {   /* 节流途中被暂停：这帧先留着下轮再说 */
                CFRelease(sb);
                /* 把基准推后，等价于暂停 */
                t0 = 0; base_pts = -1;
                continue;
            }

            CVImageBufferRef px = CMSampleBufferGetImageBuffer(sb);
            if (px) {
                vcam_buffer_push(px, (uint64_t)pts_us);
                atomic_fetch_add(&g_frames, 1);
                atomic_store(&g_pos_us, pts_us);
            }
            CFRelease(sb);
        }

        if (rd) { [rd cancelReading]; rd = nil; out = nil; }
    }
    return NULL;
}

/* 音频：直接让 AVAssetReader 输出 48k/2ch/s16 交织，跟 USB 通道同格式，
 * 推进同一个环形缓冲，注入侧完全不用区分数据来自哪里。 */
static void *album_audio_thread(void *unused) {
    (void)unused;
    @autoreleasepool {
        const int mygen = atomic_load(&g_gen);

        pthread_mutex_lock(&g_asset_lock);
        AVAsset *asset = g_asset;
        pthread_mutex_unlock(&g_asset_lock);
        if (!asset) return NULL;

        NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
        if (tracks.count == 0) {
            LOGF("素材没有音轨（将只有画面）");
            atomic_store(&g_hasaudio, 0);
            return NULL;
        }
        atomic_store(&g_hasaudio, 1);

        NSDictionary *settings = @{
            AVFormatIDKey:               @(kAudioFormatLinearPCM),
            AVSampleRateKey:             @48000.0,
            AVNumberOfChannelsKey:       @2,
            AVLinearPCMBitDepthKey:      @16,
            AVLinearPCMIsFloatKey:       @NO,
            AVLinearPCMIsBigEndianKey:   @NO,
            AVLinearPCMIsNonInterleaved: @NO,
        };

        AVAssetReader *rd = nil;
        AVAssetReaderTrackOutput *out = nil;
        int64_t t0 = 0;
        int64_t base_pts = -1;
        uint8_t *tmp = NULL;
        size_t tmpcap = 0;

        for (;;) {
            if (!still_alive(mygen)) break;

            if (!rd) {
                NSError *e = nil;
                rd = [AVAssetReader assetReaderWithAsset:asset error:&e];
                if (!rd) { LOGF("音频 reader 创建失败"); break; }
                out = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:tracks.firstObject
                                                                outputSettings:settings];
                out.alwaysCopiesSampleData = NO;
                if (![rd canAddOutput:out]) { LOGF("无法添加音频输出"); break; }
                [rd addOutput:out];
                if (![rd startReading]) { LOGF("音频 startReading 失败"); break; }
                t0 = 0;
                base_pts = -1;
            }

            if (!atomic_load(&g_playing)) {
                usleep(15000);
                continue;
            }

            CMSampleBufferRef sb = [out copyNextSampleBuffer];
            if (!sb) {
                [rd cancelReading];
                rd = nil;
                out = nil;
                if (!atomic_load(&g_loop)) break;
                continue;
            }

            CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
            int64_t pts_us = (int64_t)(CMTimeGetSeconds(pts) * 1000000.0);
            if (base_pts < 0) { base_pts = pts_us; t0 = now_us(); }
            int64_t target = t0 + (pts_us - base_pts) + atomic_load(&g_pause_acc);

            int64_t wait = target - now_us();
            if (wait > 0) usleep((useconds_t)(wait > 20000 ? 20000 : wait));

            CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
            size_t len = bb ? CMBlockBufferGetDataLength(bb) : 0;
            if (bb && len > 0) {
                if (len > tmpcap) {
                    uint8_t *n = realloc(tmp, len);
                    if (n) { tmp = n; tmpcap = len; }
                }
                if (tmp && CMBlockBufferCopyDataBytes(bb, 0, len, tmp) == kCMBlockBufferNoErr) {
                    lzkj_audio_push(tmp, len);
                    atomic_fetch_add(&g_apackets, 1);
                }
            }
            CFRelease(sb);
        }

        if (tmp) free(tmp);
        if (rd) { [rd cancelReading]; rd = nil; out = nil; }
    }
    return NULL;
}

#pragma mark - 对外接口

static void stop_threads(void) {
    atomic_fetch_add(&g_gen, 1);   /* 旧线程看到代数变化自行退出 */
}

int lzkj_album_play_path(const char *path) {
    if (!path || !*path) return 0;
    NSString *p = [NSString stringWithUTF8String:path];
    if (![[NSFileManager defaultManager] fileExistsAtPath:p]) {
        LOGF("文件不存在: %s", path);
        return 0;
    }

    NSURL *url = [NSURL fileURLWithPath:p];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url
                                            options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];

    double dur = CMTimeGetSeconds(asset.duration);
    if (!(dur > 0.1)) {
        LOGF("素材时长异常: %.3f", dur);
        return 0;
    }

    stop_threads();

    pthread_mutex_lock(&g_asset_lock);
    g_asset = asset;
    pthread_mutex_unlock(&g_asset_lock);

    atomic_store(&g_dur_us, (long long)(dur * 1000000.0));
    atomic_store(&g_pos_us, (long long)0);
    atomic_store(&g_frames, (long long)0);
    atomic_store(&g_apackets, (long long)0);
    atomic_store(&g_pause_acc, (long long)0);
    atomic_store(&g_pause_start, (long long)0);
    atomic_store(&g_active, 1);
    atomic_store(&g_playing, 1);

    NSString *nm = p.lastPathComponent;
    snprintf(g_name, sizeof(g_name), "%s",
             nm.length ? nm.UTF8String : "本地素材");

    pthread_t t;
    pthread_create(&t, NULL, album_video_thread, NULL);
    pthread_detach(t);
    pthread_create(&t, NULL, album_audio_thread, NULL);
    pthread_detach(t);

    LOGF("加载素材: %s  时长 %.2fs", g_name, dur);
    return 1;
}

void lzkj_album_play(void) {
    if (!atomic_load(&g_active)) return;
    int64_t ps = atomic_load(&g_pause_start);
    if (ps != 0) {
        atomic_fetch_add(&g_pause_acc, now_us() - ps);
        atomic_store(&g_pause_start, (long long)0);
    }
    atomic_store(&g_playing, 1);
}

void lzkj_album_pause(void) {
    if (atomic_load(&g_playing)) atomic_store(&g_pause_start, now_us());
    atomic_store(&g_playing, 0);
}

void lzkj_album_toggle(void) {
    if (atomic_load(&g_playing)) lzkj_album_pause();
    else lzkj_album_play();
}

void lzkj_album_restart(void) {
    if (!atomic_load(&g_active)) return;
    /* 最简单可靠的重头播放：用原路径重新加载一遍 */
    char path[1024];
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:@"lzkj_album.mov"];
    snprintf(path, sizeof(path), "%s", tmp.UTF8String);
    if ([[NSFileManager defaultManager] fileExistsAtPath:tmp]) {
        lzkj_album_play_path(path);
    }
}

void lzkj_album_stop(void) {
    stop_threads();
    atomic_store(&g_active, 0);
    atomic_store(&g_playing, 0);
    atomic_store(&g_pause_start, (long long)0);
    pthread_mutex_lock(&g_asset_lock);
    g_asset = nil;
    pthread_mutex_unlock(&g_asset_lock);
    LOGF("已停止");
}

void lzkj_album_set_loop(int on) { atomic_store(&g_loop, on ? 1 : 0); }
int  lzkj_album_get_loop(void)   { return atomic_load(&g_loop); }
int  lzkj_album_active(void)     { return atomic_load(&g_active); }
int  lzkj_album_playing(void)    { return atomic_load(&g_active) && atomic_load(&g_playing); }

void lzkj_album_get_stats(lzkj_album_stats_t *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->active        = atomic_load(&g_active);
    out->playing       = atomic_load(&g_playing);
    out->loop          = atomic_load(&g_loop);
    out->has_audio     = atomic_load(&g_hasaudio);
    out->width         = atomic_load(&g_w);
    out->height        = atomic_load(&g_h);
    out->fps           = atomic_load(&g_fps100) / 100.0;
    out->pos_sec       = atomic_load(&g_pos_us) / 1000000.0;
    out->dur_sec       = atomic_load(&g_dur_us) / 1000000.0;
    out->frames_out    = (uint64_t)atomic_load(&g_frames);
    out->audio_packets = (uint64_t)atomic_load(&g_apackets);
    memcpy(out->name, g_name, sizeof(out->name));
    out->name[sizeof(out->name) - 1] = '\0';
}
