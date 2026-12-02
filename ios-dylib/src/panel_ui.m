/*
 * panel_ui.m —— 手机端「LiveCam」面板（照四海原版面板复刻）
 *
 * 参照的原版形态（见 _analysis/vcam_36.png、vcam_panel.png）：
 *   - 右侧一个悬浮圆点入口，点开弹面板
 *   - 面板标题 LiveCam，副标题「选择来源模式」
 *   - 来源模式分段：DY / xhs 专属
 *   - 说明两行：「以下操作使用：DY 原有逻辑」「当前运行：USB 画面已连接」
 *   - 一排通道按钮：数据线 / 网络 / HLS（原版三种接收方式，我们只实现了数据线）
 *   - 控制按钮：暂停接收 / 重新连接 / 恢复真实相机 / 检测
 *   - 底部关闭面板
 *
 * 与原版的差别（诚实说明）：
 *   原版面板里的「相册 / 文件 / 推流」（手机本地视频源）、循环/镜像/显示/静音/环境音/扬声器/旋转、
 *   画面调节这些属于完整的回放与本地媒体层，自研 dylib 目前只做「PC 经 USB 推 H264 → 手机替换相机」，
 *   所以这些项没有放上去，避免做成点不动的假按钮。
 *
 * 实现要点（踩过的坑）：
 *   1) 必须用独立 UIWindow（level = Alert+100）才能盖在抖音全屏视频上；
 *      window 和 rootView 的 hitTest 在没点到子视图时必须返回 nil，否则整屏触摸被吞。
 *   2) iOS13+ 必须绑定有效 UIWindowScene，否则窗口不显示；+load 阶段 scene 通常还没 ForegroundActive，
 *      所以每 0.5s 重绑一次。
 *   3) UI 只在主线程 timer 里更新；socket 线程绝不能碰 UIKit。
 */
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Foundation/Foundation.h>
#include <os/log.h>
#include <mach/mach.h>
#include <math.h>
#include "panel_ui.h"
#include "album_player.h"
#include "audio_inject.h"
#include "usb_direct.h"
#include "vtb_decoder.h"
#include "vcam_buffer.h"

/* vcam_bridge.m */
extern int  lzkj_usb_service_start(void);
extern void lzkj_usb_service_stop(void);
extern int  lzkj_receive_is_paused(void);
extern void lzkj_receive_set_paused(int p);
/* rtc_hook.m */
extern void lzkj_replacement_stats(long *replaced, long *passthrough, long *err);
extern void lzkj_set_force_passthrough(int on);
extern void lzkj_set_fill_mode(int on);
extern int  lzkj_get_fill_mode(void);
extern void lzkj_set_mirror(int on);
extern int  lzkj_get_mirror(void);
extern int  lzkj_get_force_passthrough(void);

#define BALL_D    46.0
#define PANEL_H  706.0
#define PAD       14.0
#define MARGIN    10.0

static double panel_mem_mb(void) {
    struct mach_task_basic_info info;
    mach_msg_type_number_t cnt = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &cnt) != KERN_SUCCESS) return -1;
    return (double)info.resident_size / 1048576.0;
}

/* ===== 触摸穿透：没点到子视图就返回 nil ===== */
@interface LZKJPassWindow : UIWindow
@end
@implementation LZKJPassWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}
@end

@interface LZKJPassView : UIView
@end
@implementation LZKJPassView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}
@end

@interface LZKJPanelVC : UIViewController
@end
@implementation LZKJPanelVC
- (void)loadView {
    self.view = [[LZKJPassView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.view.backgroundColor = [UIColor clearColor];
    self.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
}
- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAll; }
@end

/* ===== 面板 ===== */
@interface LZKJPanelController : NSObject
+ (instancetype)shared;
- (void)install;
@end

@interface LZKJPanelController ()
- (void)build;
- (void)tick;
- (void)layoutAll;
- (UIWindowScene *)activeScene;
- (void)attachIfNeeded;
- (void)toggleExpanded;
- (void)collapse;
- (void)onPan:(UIPanGestureRecognizer *)g;
- (void)onChannel:(UIButton *)sender;
- (void)onPause;
- (void)onReconnect;
- (void)onRestoreCam;
- (void)onDetect;
- (void)onPickAlbum;
- (void)onUseUsb;
- (void)onRestart;
- (void)onToggleLoop;
- (void)onToggleDisplay;
- (void)onToggleMirror;
- (void)onToggleMute;
- (void)onDuckChanged:(UISlider *)s;
- (void)onToggleAudio;
- (void)refreshAudioTitle;
- (void)refreshSourceTitle;
- (NSString *)stateText;
- (UIColor *)stateColor;
- (UIButton *)makeBtn:(NSString *)title action:(SEL)sel;
@end

@implementation LZKJPanelController {
    LZKJPassWindow *_win;
    UIView    *_ball;
    UILabel   *_ballDots;
    UIView    *_ballDot;
    UIView    *_panel;
    UILabel   *_title;
    UILabel   *_subtitle;
    UILabel   *_note;
    UISegmentedControl *_seg;
    NSMutableArray<UIButton *> *_chanBtns;
    UIButton  *_albumBtn;
    UIButton  *_usbBtn;
    UIButton  *_pauseBtn;
    UIButton  *_restartBtn;
    UIButton  *_loopBtn;
    UIButton  *_displayBtn;
    UIButton  *_mirrorBtn;
    UIButton  *_muteBtn;
    UIButton  *_reconnectBtn;
    UIButton  *_restoreBtn;
    UIButton  *_detectBtn;
    UIButton  *_audioBtn;
    UIButton  *_closeBtn;
    UISlider  *_duckSlider;
    UILabel   *_duckLabel;
    UILabel   *_stats;
    CGPoint    _anchor;
    CGPoint    _dragStart;
    CGFloat    _panelW;
    BOOL       _expanded;
    NSTimer   *_timer;
    double     _lastDecoded;
    NSTimeInterval _lastTick;
    double     _fps;
    BOOL       _installed;
    BOOL       _built;
}

+ (instancetype)shared {
    static LZKJPanelController *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[LZKJPanelController alloc] init]; });
    return s;
}

- (void)install {
    @synchronized (self) {
        if (_installed) return;
        _installed = YES;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            [self build];
        } @catch (NSException *e) {
            os_log(OS_LOG_DEFAULT, "[lzkj][panel] 构建失败: %{public}s", e.reason.UTF8String ?: "?");
        }
    });
}

/* ---------- 小工具 ---------- */
static UIColor *clr(CGFloat v, CGFloat a) { return [UIColor colorWithWhite:v alpha:a]; }

- (UIButton *)makeBtn:(NSString *)title action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13.5];
    b.backgroundColor = clr(0.945, 1.0);
    [b setTitleColor:clr(0.14, 1.0) forState:UIControlStateNormal];
    b.layer.cornerRadius = 10.0;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

/* ---------- 构建 ---------- */
- (void)build {
    if (_built) return;

    CGRect screen = [UIScreen mainScreen].bounds;

    if (@available(iOS 13.0, *)) {
        UIWindowScene *scene = [self activeScene];
        _win = scene ? [[LZKJPassWindow alloc] initWithWindowScene:scene]
                     : [[LZKJPassWindow alloc] init];
    } else {
        _win = [[LZKJPassWindow alloc] init];
    }
    _win.frame = screen;
    _win.windowLevel = UIWindowLevelAlert + 100.0;
    _win.backgroundColor = [UIColor clearColor];
    _win.rootViewController = [[LZKJPanelVC alloc] init];
    _win.hidden = NO;

    UIView *root = _win.rootViewController.view;

    _panelW = MIN(302.0, screen.size.width - 2 * MARGIN);

    /* ---- 悬浮入口（原版是右侧绿色圆点） ---- */
    _ball = [[UIView alloc] initWithFrame:CGRectMake(0, 0, BALL_D, BALL_D)];
    _ball.backgroundColor = [UIColor colorWithRed:0.20 green:0.78 blue:0.42 alpha:0.95];
    _ball.layer.cornerRadius = BALL_D / 2.0;
    _ball.layer.shadowColor = [UIColor blackColor].CGColor;
    _ball.layer.shadowOpacity = 0.35;
    _ball.layer.shadowRadius = 6.0;
    _ball.layer.shadowOffset = CGSizeMake(0, 2);
    _ball.userInteractionEnabled = YES;

    _ballDots = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, BALL_D, BALL_D)];
    _ballDots.text = @"•••";
    _ballDots.textColor = [UIColor whiteColor];
    _ballDots.font = [UIFont boldSystemFontOfSize:16];
    _ballDots.textAlignment = NSTextAlignmentCenter;
    _ballDots.userInteractionEnabled = NO;
    [_ball addSubview:_ballDots];

    _ballDot = [[UIView alloc] initWithFrame:CGRectMake(BALL_D - 15, 5, 9, 9)];
    _ballDot.layer.cornerRadius = 4.5;
    _ballDot.backgroundColor = clr(1.0, 1.0);
    _ballDot.userInteractionEnabled = NO;
    [_ball addSubview:_ballDot];

    [_ball addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleExpanded)]];
    [_ball addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)]];

    /* ---- 面板 ---- */
    _panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, _panelW, PANEL_H)];
    _panel.backgroundColor = clr(1.0, 0.96);
    _panel.layer.cornerRadius = 18.0;
    _panel.layer.shadowColor = [UIColor blackColor].CGColor;
    _panel.layer.shadowOpacity = 0.35;
    _panel.layer.shadowRadius = 16.0;
    _panel.layer.shadowOffset = CGSizeMake(0, 6);
    _panel.hidden = YES;

    CGFloat inner = _panelW - 2 * PAD;

    _title = [[UILabel alloc] initWithFrame:CGRectMake(PAD, 12, inner, 26)];
    _title.text = @"LiveCam";
    _title.textColor = clr(0.10, 1.0);
    _title.font = [UIFont boldSystemFontOfSize:19];
    _title.textAlignment = NSTextAlignmentCenter;
    [_panel addSubview:_title];

    _subtitle = [[UILabel alloc] initWithFrame:CGRectMake(PAD, 38, inner, 16)];
    _subtitle.text = @"选择来源模式";
    _subtitle.textColor = clr(0.45, 1.0);
    _subtitle.font = [UIFont systemFontOfSize:11];
    _subtitle.textAlignment = NSTextAlignmentCenter;
    [_panel addSubview:_subtitle];

    _seg = [[UISegmentedControl alloc] initWithItems:@[@"DY", @"xhs 专属"]];
    _seg.frame = CGRectMake(PAD, 60, inner, 32);
    _seg.selectedSegmentIndex = 0;
    _seg.tintColor = clr(0.90, 1.0);
    [_seg setEnabled:NO forSegmentAtIndex:1];   /* 只走 DY 逻辑，xhs 未接入 */
    [_panel addSubview:_seg];

    _note = [[UILabel alloc] initWithFrame:CGRectMake(PAD, 98, inner, 34)];
    _note.numberOfLines = 2;
    _note.textColor = clr(0.42, 1.0);
    _note.font = [UIFont systemFontOfSize:10.5];
    _note.textAlignment = NSTextAlignmentCenter;
    _note.text = @"以下操作使用：DY 原有逻辑\n当前运行：未监听";
    [_panel addSubview:_note];

    /* 通道行：数据线 / 网络 / HLS */
    _chanBtns = [NSMutableArray array];
    CGFloat cw = (inner - 16.0) / 3.0;
    NSArray *chanTitles = @[@"数据线", @"网络", @"HLS"];
    for (int i = 0; i < 3; i++) {
        UIButton *b = [self makeBtn:chanTitles[i] action:@selector(onChannel:)];
        b.frame = CGRectMake(PAD + i * (cw + 8.0), 140, cw, 36);
        b.tag = i;
        [_panel addSubview:b];
        [_chanBtns addObject:b];
    }

    CGFloat hw = (inner - 8.0) / 2.0;

    /* ---- 画面来源：相册（手机本地） / USB 推流（电脑） ---- */
    _albumBtn = [self makeBtn:@"相册" action:@selector(onPickAlbum)];
    _albumBtn.frame = CGRectMake(PAD, 186, hw, 40);
    [_panel addSubview:_albumBtn];

    _usbBtn = [self makeBtn:@"USB 推流" action:@selector(onUseUsb)];
    _usbBtn.frame = CGRectMake(PAD + hw + 8.0, 186, hw, 40);
    [_panel addSubview:_usbBtn];

    /* ---- 两列控制网格（照四海 LiveCam） ---- */
    _pauseBtn = [self makeBtn:@"暂停播放" action:@selector(onPause)];
    _pauseBtn.frame = CGRectMake(PAD, 234, hw, 40);
    [_panel addSubview:_pauseBtn];

    _restartBtn = [self makeBtn:@"从头播放" action:@selector(onRestart)];
    _restartBtn.frame = CGRectMake(PAD + hw + 8.0, 234, hw, 40);
    [_panel addSubview:_restartBtn];

    _loopBtn = [self makeBtn:@"循环: 开" action:@selector(onToggleLoop)];
    _loopBtn.frame = CGRectMake(PAD, 282, hw, 40);
    [_panel addSubview:_loopBtn];

    _displayBtn = [self makeBtn:@"显示: 完整" action:@selector(onToggleDisplay)];
    _displayBtn.frame = CGRectMake(PAD + hw + 8.0, 282, hw, 40);
    [_panel addSubview:_displayBtn];

    _mirrorBtn = [self makeBtn:@"镜像: 关" action:@selector(onToggleMirror)];
    _mirrorBtn.frame = CGRectMake(PAD, 330, hw, 40);
    [_panel addSubview:_mirrorBtn];

    _muteBtn = [self makeBtn:@"静音: 关" action:@selector(onToggleMute)];
    _muteBtn.frame = CGRectMake(PAD + hw + 8.0, 330, hw, 40);
    [_panel addSubview:_muteBtn];

    _audioBtn = [self makeBtn:@"声音: 仅素材" action:@selector(onToggleAudio)];
    _audioBtn.frame = CGRectMake(PAD, 378, hw, 40);
    [_panel addSubview:_audioBtn];

    _detectBtn = [self makeBtn:@"检测" action:@selector(onDetect)];
    _detectBtn.frame = CGRectMake(PAD + hw + 8.0, 378, hw, 40);
    [_panel addSubview:_detectBtn];

    _reconnectBtn = [self makeBtn:@"重新连接" action:@selector(onReconnect)];
    _reconnectBtn.frame = CGRectMake(PAD, 426, hw, 40);
    [_panel addSubview:_reconnectBtn];

    _restoreBtn = [self makeBtn:@"恢复真实相机" action:@selector(onRestoreCam)];
    _restoreBtn.frame = CGRectMake(PAD + hw + 8.0, 426, hw, 40);
    [_panel addSubview:_restoreBtn];

    /* ---- 人声闪避强度（仅「素材+麦克风」模式生效） ---- */
    _duckLabel = [[UILabel alloc] initWithFrame:CGRectMake(PAD, 474, 86, 34)];
    _duckLabel.text = @"闪避 10%";
    _duckLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    _duckLabel.textColor = clr(0.42, 1.0);
    [_panel addSubview:_duckLabel];

    _duckSlider = [[UISlider alloc] initWithFrame:CGRectMake(PAD + 92, 474, inner - 92, 34)];
    _duckSlider.minimumValue = 0;
    _duckSlider.maximumValue = 100;
    _duckSlider.value = (float)lzkj_audio_get_duck_pct();
    _duckSlider.minimumTrackTintColor = [UIColor colorWithRed:0.24 green:0.51 blue:0.96 alpha:1.0];
    [_duckSlider addTarget:self action:@selector(onDuckChanged:) forControlEvents:UIControlEventValueChanged];
    [_panel addSubview:_duckSlider];

    /* ---- 统计块 ---- */
    _stats = [[UILabel alloc] initWithFrame:CGRectMake(PAD, 516, inner, 122)];
    _stats.numberOfLines = 0;
    _stats.backgroundColor = clr(0.965, 1.0);
    _stats.layer.cornerRadius = 10.0;
    _stats.clipsToBounds = YES;
    _stats.textColor = clr(0.22, 1.0);
    _stats.font = [UIFont monospacedDigitSystemFontOfSize:10.0 weight:UIFontWeightRegular];
    _stats.text = @"  统计加载中…";
    [_panel addSubview:_stats];

    _closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    _closeBtn.frame = CGRectMake(PAD, 648, inner, 40);
    [_closeBtn setTitle:@"关闭面板" forState:UIControlStateNormal];
    _closeBtn.titleLabel.font = [UIFont systemFontOfSize:14];
    _closeBtn.backgroundColor = [UIColor colorWithRed:0.94 green:0.28 blue:0.34 alpha:1.0];
    [_closeBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _closeBtn.layer.cornerRadius = 10.0;
    [_closeBtn addTarget:self action:@selector(collapse) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:_closeBtn];

    [root addSubview:_panel];
    [root addSubview:_ball];

    _anchor = CGPointMake(screen.size.width - BALL_D / 2.0 - MARGIN,
                          screen.size.height * 0.66);
    [self layoutAll];

    _lastTick = [NSDate timeIntervalSinceReferenceDate];
    _timer = [NSTimer timerWithTimeInterval:0.5 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];

    _built = YES;
    [self tick];
    os_log(OS_LOG_DEFAULT, "[lzkj][panel] LiveCam 面板已安装 %.0fx%.0f",
           screen.size.width, screen.size.height);
}

/* ---------- 窗口/布局 ---------- */
- (UIWindowScene *)activeScene {
    if (@available(iOS 13.0, *)) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)s;
            if (ws.activationState == UISceneActivationStateForegroundActive) return ws;
        }
    }
    return nil;
}

- (void)attachIfNeeded {
    if (@available(iOS 13.0, *)) {
        UIWindowScene *scene = [self activeScene];
        if (scene && _win.windowScene != scene) {
            _win.windowScene = scene;
            _win.frame = scene.coordinateSpace.bounds;
            _win.hidden = NO;
            os_log(OS_LOG_DEFAULT, "[lzkj][panel] 已绑定 scene %.0fx%.0f",
                   _win.frame.size.width, _win.frame.size.height);
            [self layoutAll];
        }
    }
}

- (void)layoutAll {
    CGRect b = _win.bounds;
    if (b.size.width < 1 || b.size.height < 1) b = [UIScreen mainScreen].bounds;

    _anchor.x = MAX(BALL_D / 2.0 + MARGIN, MIN(b.size.width - BALL_D / 2.0 - MARGIN, _anchor.x));
    _anchor.y = MAX(BALL_D / 2.0 + MARGIN, MIN(b.size.height - BALL_D / 2.0 - MARGIN, _anchor.y));
    _ball.center = _anchor;

    CGFloat x = (b.size.width - _panelW) / 2.0;
    CGFloat y = (b.size.height - PANEL_H) / 2.0;
    y = MAX(40.0, MIN(b.size.height - PANEL_H - 20.0, y));
    _panel.frame = CGRectMake(x, y, _panelW, PANEL_H);
}

/* ---------- 交互 ---------- */
- (void)toggleExpanded {
    _expanded = !_expanded;
    _panel.hidden = !_expanded;
    if (_expanded) [self layoutAll];
    [self tick];
}

- (void)collapse {
    _expanded = NO;
    _panel.hidden = YES;
}

- (void)onPan:(UIPanGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        _dragStart = _anchor;
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [g translationInView:_win];
        _anchor = CGPointMake(_dragStart.x + t.x, _dragStart.y + t.y);
        [self layoutAll];
    }
}

- (void)onChannel:(UIButton *)sender {
    if (sender.tag == 0) {
        _note.text = [NSString stringWithFormat:@"以下操作使用：DY 原有逻辑\n当前运行：%@", [self stateText]];
        return;
    }
    _note.text = @"网络 / HLS 接收尚未接入\n当前版本只支持数据线（USB 直连）";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self->_note.text = [NSString stringWithFormat:@"以下操作使用：DY 原有逻辑\n当前运行：%@", [self stateText]];
    });
    os_log(OS_LOG_DEFAULT, "[lzkj][panel] 通道 %{public}s 未接入", sender.titleLabel.text.UTF8String ?: "?");
}

- (void)onPause {
    if (lzkj_album_active()) {
        /* 本地播放：暂停/继续解码，画面停在最后一帧 */
        lzkj_album_toggle();
        _note.text = lzkj_album_playing() ? @"继续播放" : @"已暂停（画面停在当前帧）";
    } else {
        int p = !lzkj_receive_is_paused();
        lzkj_receive_set_paused(p);
        _note.text = p ? @"已暂停接收 USB 帧（画面停在当前帧）" : @"已恢复接收";
    }
    [self refreshSourceTitle];
    [self tick];
}

- (void)onReconnect {
    lzkj_usb_service_stop();
    int rc = lzkj_usb_service_start();
    lzkj_receive_set_paused(0);
    [_pauseBtn setTitle:@"暂停接收" forState:UIControlStateNormal];
    _pauseBtn.backgroundColor = clr(0.945, 1.0);
    _note.text = (rc == 0)
        ? @"已重新连接\n等待 PC 端开始推流"
        : @"重新连接失败：端口被占用";
    os_log(OS_LOG_DEFAULT, "[lzkj][panel] 重新连接 rc=%d", rc);
    [self tick];
}

- (void)onRestoreCam {
    int on = !lzkj_get_force_passthrough();
    lzkj_set_force_passthrough(on);
    if (on && lzkj_album_active()) lzkj_album_stop();   /* 还原真机前先停本地播放 */
    [_restoreBtn setTitle:(on ? @"恢复 USB 画面" : @"恢复真实相机") forState:UIControlStateNormal];
    _restoreBtn.backgroundColor = on ? [UIColor colorWithRed:1.0 green:0.82 blue:0.35 alpha:1.0] : clr(0.945, 1.0);
    [self tick];
}

- (void)onDetect {
    usb_direct_stats_t us;
    usb_direct_get_stats(&us);
    vtb_decoder_stats_t ds;
    vtb_decoder_get_stats(&ds);
    long rep = 0, pass = 0, rerr = 0;
    lzkj_replacement_stats(&rep, &pass, &rerr);

    os_log(OS_LOG_DEFAULT,
           "[lzkj][panel][检测] running=%d connected=%d recv=%llu decode=%llu fps=%.1f drop=%llu err=%llu "
           "session=%d %dx%d repl=%ld pass=%ld replerr=%ld buf=%d mem=%.0fMB paused=%d realcam=%d",
           us.running, us.connected,
           (unsigned long long)us.video_frames, (unsigned long long)ds.decoded, _fps,
           (unsigned long long)ds.dropped, (unsigned long long)ds.errors,
           ds.session, ds.width, ds.height,
           rep, pass, rerr, vcam_buffer_count(), panel_mem_mb(),
           lzkj_receive_is_paused(), lzkj_get_force_passthrough());
    _note.text = @"检测结果已写入系统日志（lzkj）";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self->_note.text = [NSString stringWithFormat:@"以下操作使用：DY 原有逻辑\n当前运行：%@", [self stateText]];
    });
}

/* ---------- 画面来源 ---------- */
- (void)onPickAlbum {
    if (!lzkj_album_pick()) {
        _note.text = @"打不开相册选择器";
        return;
    }
    _note.text = @"已打开相册\n选一个视频，选完自动开始播放并接管相机";
}

- (void)onUseUsb {
    if (lzkj_album_active()) {
        lzkj_album_stop();
        _note.text = @"已停止本地播放\n切到 USB 推流，等电脑端开始推流";
    } else {
        _note.text = @"当前就是 USB 推流\n在电脑端点「一键推流」";
    }
    [self tick];
}

- (void)onRestart {
    lzkj_album_restart();
    _note.text = @"已从头播放";
}

- (void)onToggleLoop {
    int on = !lzkj_album_get_loop();
    lzkj_album_set_loop(on);
    [_loopBtn setTitle:(on ? @"循环: 开" : @"循环: 关") forState:UIControlStateNormal];
    _note.text = on ? @"播放到结尾自动从头再来" : @"播放到结尾停在最后一帧";
}

- (void)onToggleDisplay {
    int fill = !lzkj_get_fill_mode();
    lzkj_set_fill_mode(fill);
    [_displayBtn setTitle:(fill ? @"显示: 填充" : @"显示: 完整") forState:UIControlStateNormal];
    _displayBtn.backgroundColor = fill
        ? [UIColor colorWithRed:0.24 green:0.51 blue:0.96 alpha:1.0] : clr(0.945, 1.0);
    [_displayBtn setTitleColor:(fill ? [UIColor whiteColor] : clr(0.45, 1.0))
                      forState:UIControlStateNormal];
    _note.text = fill ? @"填充：等比放大铺满屏幕，超出部分裁掉"
                      : @"完整：等比缩放到屏幕内，空的地方留黑边";
}

- (void)onToggleMirror {
    int on = !lzkj_get_mirror();
    lzkj_set_mirror(on);
    [_mirrorBtn setTitle:(on ? @"镜像: 开" : @"镜像: 关") forState:UIControlStateNormal];
    _mirrorBtn.backgroundColor = on
        ? [UIColor colorWithRed:0.24 green:0.51 blue:0.96 alpha:1.0] : clr(0.945, 1.0);
    [_mirrorBtn setTitleColor:(on ? [UIColor whiteColor] : clr(0.45, 1.0))
                     forState:UIControlStateNormal];
    _note.text = on ? @"画面已左右镜像" : @"画面已恢复正常方向";
}

- (void)onToggleMute {
    int on = !lzkj_audio_get_mute();
    lzkj_audio_set_mute(on);
    [_muteBtn setTitle:(on ? @"静音: 开" : @"静音: 关") forState:UIControlStateNormal];
    _muteBtn.backgroundColor = on
        ? [UIColor colorWithRed:1.0 green:0.72 blue:0.30 alpha:1.0] : clr(0.945, 1.0);
    [_muteBtn setTitleColor:(on ? [UIColor whiteColor] : clr(0.45, 1.0))
                   forState:UIControlStateNormal];
    _note.text = on ? @"素材已静音（麦克风不受影响）" : @"素材声音已恢复";
}

- (void)onDuckChanged:(UISlider *)sl {
    int pct = (int)lroundf(sl.value);
    lzkj_audio_set_duck_pct(pct);
    _duckLabel.text = [NSString stringWithFormat:@"闪避 %d%%", pct];
}

/* ---------- 声音三档 ---------- */
- (void)onToggleAudio {
    int m = (lzkj_audio_get_mode() + 1) % 3;
    lzkj_audio_set_mode(m);
    [self refreshAudioTitle];
    [self refreshSourceTitle];

    if (m == LZKJ_AUDIO_MODE_MIC) {
        _note.text = @"声音：仅手机麦克风\n素材原声完全不进直播";
    } else if (m == LZKJ_AUDIO_MODE_SRC) {
        _note.text = @"声音：仅素材原声\n麦克风完全不进直播";
    } else {
        _note.text = [NSString stringWithFormat:
                      @"声音：素材 + 麦克风\n你一说话，素材自动压到 %d%%（闪避）",
                      lzkj_audio_get_duck_pct()];
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self->_note.text = [NSString stringWithFormat:@"以下操作使用：DY 原有逻辑\n当前运行：%@", [self stateText]];
    });
}

- (void)refreshAudioTitle {
    int m = lzkj_audio_get_mode();
    NSString *t = (m == LZKJ_AUDIO_MODE_MIC) ? @"声音: 仅麦克风"
                : (m == LZKJ_AUDIO_MODE_SRC) ? @"声音: 仅素材"
                :                              @"声音: 混合+闪避";
    [_audioBtn setTitle:t forState:UIControlStateNormal];

    UIColor *bg = (m == LZKJ_AUDIO_MODE_MIC) ? clr(0.945, 1.0)
                : (m == LZKJ_AUDIO_MODE_SRC) ? [UIColor colorWithRed:0.24 green:0.51 blue:0.96 alpha:1.0]
                :                              [UIColor colorWithRed:0.42 green:0.32 blue:0.86 alpha:1.0];
    _audioBtn.backgroundColor = bg;
    [_audioBtn setTitleColor:(m == LZKJ_AUDIO_MODE_MIC ? clr(0.45, 1.0) : [UIColor whiteColor])
                    forState:UIControlStateNormal];
}

- (void)refreshSourceTitle {
    int album = lzkj_album_active();
    int playing = lzkj_album_playing();

    _albumBtn.backgroundColor = album
        ? [UIColor colorWithRed:0.24 green:0.51 blue:0.96 alpha:1.0] : clr(0.945, 1.0);
    [_albumBtn setTitleColor:(album ? [UIColor whiteColor] : clr(0.45, 1.0))
                    forState:UIControlStateNormal];

    _usbBtn.backgroundColor = album ? clr(0.945, 1.0)
        : [UIColor colorWithRed:0.24 green:0.51 blue:0.96 alpha:1.0];
    [_usbBtn setTitleColor:(album ? clr(0.45, 1.0) : [UIColor whiteColor])
                  forState:UIControlStateNormal];

    [_pauseBtn setTitle:(playing ? @"暂停播放" : (album ? @"继续播放" : @"暂停播放"))
               forState:UIControlStateNormal];
    _pauseBtn.backgroundColor = (!playing && album)
        ? [UIColor colorWithRed:1.0 green:0.82 blue:0.35 alpha:1.0] : clr(0.945, 1.0);
    [_pauseBtn setTitleColor:(!playing && album) ? [UIColor whiteColor] : clr(0.45, 1.0)
                    forState:UIControlStateNormal];
}

/* ---------- 状态 ---------- */
- (NSString *)stateText {
    usb_direct_stats_t us;
    usb_direct_get_stats(&us);
    vtb_decoder_stats_t ds;
    vtb_decoder_get_stats(&ds);

    if (lzkj_get_force_passthrough()) return @"真实相机";
    if (lzkj_album_active()) {
        return lzkj_album_playing() ? @"本地播放中" : @"本地已暂停";
    }
    if (lzkj_receive_is_paused()) return @"已暂停接收";
    if (!us.running) return @"未监听";
    if (!us.connected) return @"等待 PC 连接";
    if (ds.decoded > 0) {
        long rep = 0;
        lzkj_replacement_stats(&rep, NULL, NULL);
        if (rep > 0) return @"USB 画面已连接";
        return @"解码正常 · 未替换相机帧";
    }
    if (ds.errors > 0) return @"解码失败";
    return @"已连接 · 等首帧";
}

- (UIColor *)stateColor {
    usb_direct_stats_t us;
    usb_direct_get_stats(&us);
    vtb_decoder_stats_t ds;
    vtb_decoder_get_stats(&ds);

    if (lzkj_get_force_passthrough()) return [UIColor colorWithRed:0.60 green:0.60 blue:0.62 alpha:1.0];
    if (lzkj_receive_is_paused())    return [UIColor colorWithRed:1.00 green:0.78 blue:0.25 alpha:1.0];
    if (!us.running)                 return [UIColor colorWithRed:0.60 green:0.60 blue:0.62 alpha:1.0];
    if (!us.connected)               return [UIColor colorWithRed:1.00 green:0.78 blue:0.25 alpha:1.0];
    if (ds.decoded > 0) {
        long rep = 0;
        lzkj_replacement_stats(&rep, NULL, NULL);
        if (rep > 0) return [UIColor colorWithRed:0.16 green:0.76 blue:0.38 alpha:1.0];
        return [UIColor colorWithRed:1.00 green:0.78 blue:0.25 alpha:1.0];
    }
    if (ds.errors > 0)               return [UIColor colorWithRed:1.00 green:0.35 blue:0.32 alpha:1.0];
    return [UIColor colorWithRed:1.00 green:0.78 blue:0.25 alpha:1.0];
}

/* ---------- 刷新 ---------- */
- (void)tick {
    if (!_built) return;
    [self attachIfNeeded];

    usb_direct_stats_t us;
    usb_direct_get_stats(&us);
    vtb_decoder_stats_t ds;
    vtb_decoder_get_stats(&ds);
    long rep = 0, pass = 0, rerr = 0;
    lzkj_replacement_stats(&rep, &pass, &rerr);

    lzkj_audio_stats_t as;
    lzkj_audio_get_stats(&as);
    NSString *audio_desc;
    if (as.mode == LZKJ_AUDIO_MODE_MIC) {
        audio_desc = @"仅麦克风";
    } else if (as.packets == 0) {
        audio_desc = (as.mode == LZKJ_AUDIO_MODE_MIX) ? @"混合(无素材)" : @"仅素材(无数据)";
    } else if (as.frames_out == 0) {
        /* 有素材数据，但我们一帧都没注入进去 → hook 没命中抖音的采集路径 */
        audio_desc = @"未接入→真麦";
    } else if (as.underrun > as.frames_out / 30) {
        audio_desc = @"断续";
    } else if (as.mute) {
        audio_desc = @"素材已静音";
    } else {
        audio_desc = (as.mode == LZKJ_AUDIO_MODE_MIX) ? @"混合+闪避" : @"仅素材";
    }

    /* 画面来源 */
    lzkj_album_stats_t al;
    lzkj_album_get_stats(&al);
    NSString *src_desc;
    if (al.active) {
        src_desc = [NSString stringWithFormat:@"相册 %s (%@ %.1f/%.1fs)",
                    al.name, al.playing ? @"播放中" : @"暂停", al.pos_sec, al.dur_sec];
    } else {
        src_desc = @"USB 推流(电脑)";
    }

    /* 音频通路诊断：抖音采集走得通没 */
    NSString *path_desc;
    if (as.au_filled > 0) {
        path_desc = [NSString stringWithFormat:@"AU %uHz/%uch", as.au_rate, as.au_ch];
    } else if (as.au_input > 0) {
        path_desc = @"AU 已采到·未写入";
    } else if (as.tap_calls > 0) {
        path_desc = @"AVAudioEngine tap";
    } else if (as.cap_audio_seen > 0) {
        path_desc = @"AVCapture";
    } else if (as.au_hooked) {
        path_desc = @"AU 已挂·未调用";
    } else {
        path_desc = @"未命中";
    }

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    double dt = now - _lastTick;
    if (dt > 0.05 && dt < 5.0) {
        double d = (double)ds.decoded - _lastDecoded;
        if (d < 0) d = 0;
        _fps = _fps * 0.6 + (d / dt) * 0.4;
        _lastDecoded = (double)ds.decoded;
        _lastTick = now;
    }

    [self refreshAudioTitle];

    /* 悬浮球颜色 = 当前状态 */
    UIColor *c = [self stateColor];
    _ball.backgroundColor = [c colorWithAlphaComponent:0.95];

    /* 通道按钮高亮：数据线常态激活 */
    for (UIButton *b in _chanBtns) {
        BOOL on = (b.tag == 0);
        b.backgroundColor = on ? [UIColor colorWithRed:0.24 green:0.51 blue:0.96 alpha:1.0] : clr(0.945, 1.0);
        [b setTitleColor:(on ? [UIColor whiteColor] : clr(0.55, 1.0)) forState:UIControlStateNormal];
    }

    /* 说明区（用户刚点了别的按钮时不要被覆盖） */
    NSString *want = [NSString stringWithFormat:@"以下操作使用：DY 原有逻辑\n当前运行：%@", [self stateText]];
    if ([_note.text hasPrefix:@"以下操作使用"]) _note.text = want;

    if (!_expanded) return;

    NSString *res = (ds.width > 0) ? [NSString stringWithFormat:@"%dx%d", ds.width, ds.height] : @"--";
    _stats.text = [NSString stringWithFormat:
        @"  来源 %@\n"
        @"  分辨率 %@    会话 %@\n"
        @"  接收 %llu 帧    解码 %llu 帧\n"
        @"  帧率 %.1f fps    丢 %llu\n"
        @"  错误 %llu    替换 %ld    透传 %ld\n"
        @"  声音 %@    素材增益 %d%%\n"
        @"  注入 %llu 帧    欠载 %llu    通路 %@\n"
        @"  缓冲 %d 帧    内存 %.0f MB",
        src_desc,
        res, (ds.session ? @"就绪" : @"--"),
        (unsigned long long)us.video_frames,
        (unsigned long long)ds.decoded,
        _fps,
        (unsigned long long)ds.dropped,
        (unsigned long long)(ds.errors + rerr),
        rep, pass,
        audio_desc,
        as.duck_gain_pct,
        (unsigned long long)as.frames_out,
        (unsigned long long)as.underrun,
        path_desc,
        vcam_buffer_count(),
        panel_mem_mb()];
}

@end

void lzkj_panel_install(void) {
    [[LZKJPanelController shared] install];
}
