import { createRouter, createWebHashHistory } from "vue-router";

const router = createRouter({
  history: createWebHashHistory(),
  routes: [
    { path: "/", component: () => import("../views/HomeView.vue"), meta: { title: "首页" } },
    { path: "/agent", component: () => import("../views/AgentView.vue"), meta: { title: "智能体直播" } },
    { path: "/usb", component: () => import("../views/UsbView.vue"), meta: { title: "USB VCam 注入" } },
    { path: "/capture", component: () => import("../views/CaptureView.vue"), meta: { title: "采集卡输入" } },
    { path: "/streaming", component: () => import("../views/StreamingView.vue"), meta: { title: "流媒体" } },
    { path: "/danmaku", component: () => import("../views/DanmakuView.vue"), meta: { title: "弹幕互动" } },
    { path: "/asr", component: () => import("../views/AsrView.vue"), meta: { title: "语音识别" } },
    { path: "/settings", component: () => import("../views/SettingsView.vue"), meta: { title: "设置" } },
  ],
});

export default router;
