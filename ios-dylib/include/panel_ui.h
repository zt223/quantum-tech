#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// 安装悬浮面板（参照四海手机端「USB 直连」面板）。
// 线程安全：内部自己 dispatch 到主线程；重复调用只生效一次。
void lzkj_panel_install(void);

#ifdef __cplusplus
}
#endif
