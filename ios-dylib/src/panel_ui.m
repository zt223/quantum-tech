/*
 * panel_ui.m —— 手机端「USB 直连」悬浮面板（参照四海原版面板）
 *
 * 背景：
 *   四海手机端有独立的 LiveCam 面板，用户可以在里面开关 USB 直连、看连接状态。
 *   我们自研 dylib 之前没有任何 UI，监听只在 +load 时起一次：
 *   一旦掉线 / bind 失败 / 用户想手动重启，只能把抖音上滑杀掉重开。这个面板就是补这个缺口。
 *
 * 形态：
 *   - 收起：右侧一个 54pt 半透明悬浮球，上面状态点（灰/黄/绿/红）
 *   - 展开：点球弹出一张卡片，含开关、状态、分辨率、接收/解码帧、丢帧、错误、替换、缓冲、内存
 *   - 球和卡片都可拖动，位置不挡画面
 *
 * 实现要点（都踩过坑）：
 *   1) 用独立 UIWindow（windowLevel = Alert+100）才能盖在抖音全屏视频上；
 *      窗口和 rootView 的 hitTest 都要「没点到子视图就返回 nil」，否则整屏触摸被吞。
 *   2) iOS13+ 必须绑定有效的 UIWindowScene，否则 window 不显示；
 *      +load 阶段 scene 往往还没 ForegroundActive，所以每 0.5s 重绑一次。
 *   3) 不能在后台线程碰 UIKit —— usb_direct_start 会在新线程跑 socket，UI 更新只走主线程 timer。
 */
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Foundation/Foundation.h>
#include <os/log.h>
#include <mach/mach.h>
#include "panel_ui.h"
#include "usb_direct.h"
#include "vtb_decoder.h"
#include "vcam_buffer.h"

/* vcam_bridge.m 提供 */
extern int  lzkj_usb_service_start(void);
extern void lzkj_usb_service_stop(void);
/* rtc_hook.m 提供 */
extern void lzkj_replacement_stats(long *replaced, long *passthrough, long *err);

#define CARD_W   252.0
#define CARD_H   234.0
#define BALL_D    54.0
#define MARGIN    10.0

static double panel_resident_mb(void) {
    struct mach_task_basic_info info;
    mach_msg_type_number_t cnt = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &cnt) != KERN_SUCCESS) return -1;
    return (double)info.resident_size / 1048576.0;
}

/* ===== 触摸穿透：没点到子视图就返回 nil，否则整屏被吞 ===== */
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

/* ===== 面板控制器 ===== */
@interface LZKJPanelController : NSObject
+ (instancetype)shared;
- (void)install;
@end

/* 私有方法前置声明（同文件后定义，避免 clang 把返回值当 id） */
@interface LZKJPanelController ()
- (void)build;
- (void)tick;
- (void)layout;
- (UIWindowScene *)activeScene;
- (void)attachIfNeeded;
- (void)onTapBall;
- (void)onSwitch;
- (void)onPan:(UIPanGestureRecognizer *)g;
- (void)collapse;
@end

@implementation LZKJPanelController {
    LZKJPassWindow *_win;
    UIView        *_ball;
    UILabel       *_ballText;
    UIView        *_dot;
    UIView        *_card;
    UILabel       *_title;
    UILabel       *_state;
    UIView        *_dot2;
    UISwitch      *_sw;
    UILabel       *_info;
    UILabel       *_hint;
    CGPoint        _anchor;
    CGPoint        _dragStart;
    BOOL           _expanded;
    NSTimer       *_timer;
    double         _lastDecoded;
    NSTimeInterval _lastTick;
    double         _fps;
    BOOL           _installed;
    BOOL           _built;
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
    /* ---- 悬浮球 ---- */
    _ball = [[UIView alloc] initWithFrame:CGRectMake(0, 0, BALL_D, BALL_D)];
    _ball.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.62];
    _ball.layer.cornerRadius = BALL_D / 2.0;
    _ball.layer.borderWidth = 1.0;
    _ball.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    _ball.layer.shadowColor = [UIColor blackColor].CGColor;
    _ball.layer.shadowOpacity = 0.35;
    _ball.layer.shadowRadius = 6.0;
    _ball.layer.shadowOffset = CGSizeMake(0, 2);
    _ball.userInteractionEnabled = YES;

    _ballText = [[UILabel alloc] initWithFrame:CGRectMake(0, BALL_D / 2.0 - 8, BALL_D, 16)];
    _ballText.text = @"USB";
    _ballText.textColor = [UIColor whiteColor];
    _ballText.font = [UIFont boldSystemFontOfSize:11];
    _ballText.textAlignment = NSTextAlignmentCenter;
    _ballText.userInteractionEnabled = NO;
    [_ball addSubview:_ballText];

    _dot = [[UIView alloc] initWithFrame:CGRectMake(BALL_D - 17, 7, 10, 10)];
    _dot.layer.cornerRadius = 5.0;
    _dot.backgroundColor = [UIColor grayColor];
    _dot.userInteractionEnabled = NO;
    [_ball addSubview:_dot];

    [_ball addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTapBall)]];
    [_ball addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)]];

    /* ---- 卡片 ---- */
    _card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, CARD_W, CARD_H)];
    _card.backgroundColor = [UIColor colorWithWhite:0.07 alpha:0.91];
    _card.layer.cornerRadius = 16.0;
    _card.layer.borderWidth = 1.0;
    _card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
    _card.layer.shadowColor = [UIColor blackColor].CGColor;
    _card.layer.shadowOpacity = 0.4;
    _card.layer.shadowRadius = 12.0;
    _card.layer.shadowOffset = CGSizeMake(0, 4);
    _card.hidden = YES;

    _title = [[UILabel alloc] initWithFrame:CGRectMake(14, 12, 160, 20)];
    _title.text = @"USB 直连";
    _title.textColor = [UIColor whiteColor];
    _title.font = [UIFont boldSystemFontOfSize:15];
    _title.userInteractionEnabled = YES;
    [_title addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)]];
    [_card addSubview:_title];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(CARD_W - 40, 6, 32, 30);
    [close setTitle:@"✕" forState:UIControlStateNormal];
    [close setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.55] forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:15];
    [close addTarget:self action:@selector(collapse) forControlEvents:UIControlEventTouchUpInside];
    [_card addSubview:close];

    _dot2 = [[UIView alloc] initWithFrame:CGRectMake(14, 47, 10, 10)];
    _dot2.layer.cornerRadius = 5.0;
    _dot2.backgroundColor = [UIColor grayColor];
    [_card addSubview:_dot2];

    _state = [[UILabel alloc] initWithFrame:CGRectMake(30, 39, CARD_W - 100, 22)];
    _state.text = @"未监听";
    _state.textColor = [UIColor whiteColor];
    _state.font = [UIFont systemFontOfSize:13];
    [_card addSubview:_state];

    _sw = [[UISwitch alloc] initWithFrame:CGRectMake(CARD_W - 14 - 51, 34, 51, 31)];
    _sw.onTintColor = [UIColor colorWithRed:0.18 green:0.78 blue:0.45 alpha:1.0];
    _sw.transform = CGAffineTransformMakeScale(0.82, 0.82);
    [_sw addTarget:self action:@selector(onSwitch) forControlEvents:UIControlEventValueChanged];
    [_card addSubview:_sw];

    _info = [[UILabel alloc] initWithFrame:CGRectMake(14, 70, CARD_W - 28, 130)];
    _info.numberOfLines = 0;
    _info.textColor = [UIColor colorWithWhite:1.0 alpha:0.82];
    _info.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    _info.text = @"--";
    [_card addSubview:_info];

    _hint = [[UILabel alloc] initWithFrame:CGRectMake(14, CARD_H - 30, CARD_W - 28, 20)];
    _hint.font = [UIFont systemFontOfSize:10];
    _hint.textColor = [UIColor colorWithWhite:1.0 alpha:0.45];
    _hint.text = @"端口 38471";
    [_card addSubview:_hint];

    [root addSubview:_card];
    [root addSubview:_ball];

    _anchor = CGPointMake(screen.size.width - BALL_D / 2.0 - MARGIN,
                          screen.size.height * 0.62);
    [self layout];

    _lastTick = [NSDate timeIntervalSinceReferenceDate];
    _timer = [NSTimer timerWithTimeInterval:0.5 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];

    _built = YES;
    [self tick];
    os_log(OS_LOG_DEFAULT, "[lzkj][panel] 面板已安装 %.0fx%.0f", screen.size.width, screen.size.height);
}

/* ---------- 窗口绑定 ---------- */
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
            [self layout];
        }
    }
}

/* ---------- 布局 ---------- */
- (void)layout {
    CGRect b = _win.bounds;
    if (b.size.width < 1 || b.size.height < 1) b = [UIScreen mainScreen].bounds;

    _anchor.x = MAX(BALL_D / 2.0 + MARGIN, MIN(b.size.width - BALL_D / 2.0 - MARGIN, _anchor.x));
    _anchor.y = MAX(BALL_D / 2.0 + MARGIN + 40.0, MIN(b.size.height - BALL_D / 2.0 - MARGIN, _anchor.y));
    _ball.center = _anchor;

    CGFloat x = _anchor.x - CARD_W + BALL_D / 2.0;
    x = MAX(MARGIN, MIN(b.size.width - CARD_W - MARGIN, x));
    CGFloat yAbove = _anchor.y - BALL_D / 2.0 - 10.0 - CARD_H;
    CGFloat y = (yAbove >= MARGIN + 30.0) ? yAbove : (_anchor.y + BALL_D / 2.0 + 10.0);
    _card.frame = CGRectMake(x, y, CARD_W, CARD_H);
}

/* ---------- 交互 ---------- */
- (void)onTapBall {
    _expanded = !_expanded;
    _card.hidden = !_expanded;
    [self layout];
    [self tick];
}

- (void)collapse {
    _expanded = NO;
    _card.hidden = YES;
    [self layout];
}

- (void)onPan:(UIPanGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        _dragStart = _anchor;
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [g translationInView:_win];
        _anchor = CGPointMake(_dragStart.x + t.x, _dragStart.y + t.y);
        [self layout];
    }
}

- (void)onSwitch {
    if (_sw.isOn) {
        int rc = lzkj_usb_service_start();
        os_log(OS_LOG_DEFAULT, "[lzkj][panel] 打开 USB 直连 rc=%d", rc);
        if (rc != 0) {
            _sw.on = NO;
            _hint.text = @"启动失败：端口被占用或已在运行";
        }
    } else {
        lzkj_usb_service_stop();
        os_log(OS_LOG_DEFAULT, "[lzkj][panel] 关闭 USB 直连");
    }
    [self tick];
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

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    double dt = now - _lastTick;
    if (dt > 0.05 && dt < 5.0) {
        double d = (double)ds.decoded - _lastDecoded;
        if (d < 0) d = 0;
        _fps = _fps * 0.6 + (d / dt) * 0.4;
        _lastDecoded = (double)ds.decoded;
        _lastTick = now;
    }

    UIColor *color = [UIColor grayColor];
    NSString *st = @"未监听";
    NSString *hint = @"监听已关闭，打开开关重新开始";

    if (us.running) {
        if (!us.connected) {
            color = [UIColor colorWithRed:1.00 green:0.78 blue:0.20 alpha:1.0];
            st = @"等待 PC 连接";
            hint = @"PC 端选择本机设备并开始推流";
        } else if (ds.decoded > 0) {
            color = [UIColor colorWithRed:0.20 green:0.85 blue:0.45 alpha:1.0];
            st = @"推流中";
            hint = [NSString stringWithFormat:@"端口 38471 · 已收 %.1f MB",
                    (double)us.video_bytes / 1048576.0];
        } else if (ds.errors > 0) {
            color = [UIColor colorWithRed:1.00 green:0.35 blue:0.30 alpha:1.0];
            st = @"解码失败";
            hint = @"等关键帧重建，仍在失败就在 PC 端重开推流";
        } else {
            color = [UIColor colorWithRed:1.00 green:0.78 blue:0.20 alpha:1.0];
            st = @"已连接 · 等首帧";
            hint = @"等待 IDR 关键帧";
        }
    }

    _dot.backgroundColor = color;
    _dot2.backgroundColor = color;
    _ball.layer.borderColor = [color colorWithAlphaComponent:0.85].CGColor;
    _state.text = st;
    _hint.text = hint;

    if (!_sw.isTracking && _sw.isOn != (us.running != 0)) {
        [_sw setOn:(us.running != 0) animated:YES];
    }

    NSString *res = (ds.width > 0)
        ? [NSString stringWithFormat:@"%dx%d", ds.width, ds.height]
        : @"--";

    _info.text = [NSString stringWithFormat:
        @"分辨率   %@\n"
        @"接收      %llu 帧\n"
        @"解码      %llu 帧  %.1f fps\n"
        @"丢帧      %llu\n"
        @"错误      %llu\n"
        @"替换      %ld 帧  透传 %ld\n"
        @"缓冲      %d 帧  内存 %.0f MB",
        res,
        (unsigned long long)us.video_frames,
        (unsigned long long)ds.decoded,
        _fps,
        (unsigned long long)ds.dropped,
        (unsigned long long)(ds.errors + rerr),
        rep, pass,
        vcam_buffer_count(),
        panel_resident_mb()];
}

@end

void lzkj_panel_install(void) {
    [[LZKJPanelController shared] install];
}
