<template>
  <div class="app-shell">
    <aside class="sidebar">
      <div class="brand">
        <div class="brand-avatar">Q</div>
        <div>
          <strong>量子科技</strong>
          <span>AI 直播控制台</span>
        </div>
      </div>

      <nav class="nav">
        <button
          v-for="item in navItems"
          :key="item.path"
          :class="['nav-item', { active: route.path === item.path }]"
          @click="router.push(item.path)"
        >
          <component :is="item.icon" :size="18" />
          <span>{{ item.label }}</span>
          <span v-if="item.badge" class="nav-badge">{{ item.badge }}</span>
        </button>
      </nav>

      <div class="sidebar-footer">
        <div v-if="licenseDays !== null" class="license-info">
          <span class="license-dot" :class="{ active: licenseDays > 7 }" />
          {{ licenseDays > 0 ? `${licenseDays} 天剩余` : "已过期" }}
        </div>
        <div class="version">v0.1.0-beta</div>
      </div>
    </aside>

    <div class="main">
      <header class="topbar">
        <div class="top-status">
          <span class="runtime-status" :class="{ active: usbActive || ffmpegActive || mediamtxActive }">
            <span class="status-dot" />
            {{ statusLabel }}
          </span>
        </div>
        <div class="top-actions">
          <button class="btn btn-secondary" @click="refreshAll">
            <RefreshCw :size="14" /> 刷新
          </button>
        </div>
      </header>

      <main class="content">
        <router-view />
      </main>
    </div>
  </div>
</template>

<script setup lang="ts">
import { computed, onMounted } from "vue";
import { useRoute, useRouter } from "vue-router";
import {
  Home, Bot, MonitorUp, MonitorSmartphone, Wifi, MessageSquare,
  Ear, Settings, RefreshCw,
} from "lucide-vue-next";
import { useExternalStore } from "./stores/external";
import { useUsbStore } from "./stores/usb";
import { useFfmpegStore } from "./stores/ffmpeg";
import { useMediamtxStore } from "./stores/mediamtx";

const route = useRoute();
const router = useRouter();
const externalStore = useExternalStore();
const usbStore = useUsbStore();
const ffmpegStore = useFfmpegStore();
const mediamtxStore = useMediamtxStore();

const licenseDays = computed(() => 30); // placeholder

const navItems = [
  { path: "/", label: "首页", icon: Home },
  { path: "/agent", label: "智能体直播", icon: Bot },
  { path: "/usb", label: "USB VCam", icon: MonitorSmartphone, badge: usbStore.status.active ? "LIVE" : "" },
  { path: "/capture", label: "采集卡输入", icon: MonitorUp },
  { path: "/streaming", label: "流媒体", icon: Wifi, badge: mediamtxStore.status.active ? "ON" : "" },
  { path: "/danmaku", label: "弹幕互动", icon: MessageSquare },
  { path: "/asr", label: "语音识别", icon: Ear },
  { path: "/settings", label: "设置", icon: Settings },
];

const usbActive = computed(() => usbStore.status.active);
const ffmpegActive = computed(() => ffmpegStore.status.active);
const mediamtxActive = computed(() => mediamtxStore.status.active);

const statusLabel = computed(() => {
  const active: string[] = [];
  if (mediamtxActive.value) active.push("MediaMTX");
  if (usbActive.value) active.push("USB VCam");
  if (ffmpegActive.value) active.push("FFmpeg");
  return active.length ? active.join(" + ") : "待机";
});

async function refreshAll() {
  await Promise.all([
    externalStore.load().catch(() => {}),
    usbStore.refresh().catch(() => {}),
    ffmpegStore.refresh().catch(() => {}),
    mediamtxStore.refresh().catch(() => {}),
  ]);
}

onMounted(refreshAll);
</script>

<style scoped>
.app-shell {
  display: flex;
  height: 100vh;
  background: var(--color-bg);
}

.sidebar {
  width: var(--sidebar-width);
  background: var(--color-surface);
  border-right: 1px solid var(--color-border);
  display: flex;
  flex-direction: column;
  padding: var(--spacing-lg) 0;
  flex-shrink: 0;
}

.brand {
  display: flex;
  align-items: center;
  gap: var(--spacing-md);
  padding: 0 var(--spacing-lg) var(--spacing-lg);
  border-bottom: 1px solid var(--color-border);
}
.brand-avatar {
  width: 40px; height: 40px;
  background: linear-gradient(135deg, var(--color-primary), var(--color-accent));
  border-radius: var(--radius-md);
  display: flex; align-items: center; justify-content: center;
  font-weight: 700; font-size: 18px; color: white;
}
.brand strong { display: block; font-size: var(--font-size-lg); }
.brand span { font-size: var(--font-size-xs); color: var(--color-text-dim); }

.nav {
  flex: 1;
  padding: var(--spacing-lg) var(--spacing-sm);
  display: flex;
  flex-direction: column;
  gap: 2px;
  overflow-y: auto;
}
.nav-item {
  display: flex;
  align-items: center;
  gap: var(--spacing-md);
  padding: 10px var(--spacing-md);
  border-radius: var(--radius-md);
  color: var(--color-text-dim);
  font-size: var(--font-size-sm);
  font-weight: 500;
  transition: all 0.15s;
}
.nav-item:hover { background: var(--color-surface-2); color: var(--color-text); }
.nav-item.active {
  background: var(--color-primary);
  color: white;
}
.nav-badge {
  margin-left: auto;
  font-size: 10px;
  padding: 1px 6px;
  border-radius: 999px;
  background: rgba(99,102,241,0.3);
  color: white;
}
.nav-item:not(.active) .nav-badge {
  background: rgba(239,68,68,0.2);
  color: var(--color-danger);
}

.sidebar-footer {
  padding: var(--spacing-md) var(--spacing-lg);
  border-top: 1px solid var(--color-border);
  display: flex;
  justify-content: space-between;
  align-items: center;
  font-size: var(--font-size-xs);
  color: var(--color-text-dim);
}
.license-info { display: flex; align-items: center; gap: 6px; }
.license-dot { width: 6px; height: 6px; border-radius: 50%; background: var(--color-danger); }
.license-dot.active { background: var(--color-success); }

.main {
  flex: 1;
  display: flex;
  flex-direction: column;
  overflow: hidden;
}

.topbar {
  height: var(--topbar-height);
  background: var(--color-surface);
  border-bottom: 1px solid var(--color-border);
  display: flex;
  align-items: center;
  justify-content: space-between;
  padding: 0 var(--spacing-lg);
}
.top-status { display: flex; align-items: center; gap: var(--spacing-md); }
.runtime-status {
  display: flex; align-items: center; gap: 8px;
  font-size: var(--font-size-sm); color: var(--color-text-dim);
}
.runtime-status.active { color: var(--color-success); }
.status-dot {
  width: 8px; height: 8px; border-radius: 50%;
  background: var(--color-text-dimmer);
}
.runtime-status.active .status-dot {
  background: var(--color-success);
  animation: pulse 2s infinite;
}
@keyframes pulse { 0%,100% { opacity: 1 } 50% { opacity: 0.4 } }

.content {
  flex: 1;
  overflow-y: auto;
  padding: var(--spacing-xl);
}
</style>
