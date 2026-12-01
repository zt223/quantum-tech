<template>
  <div class="page">
    <section class="section">
      <h1>首页</h1>
      <p class="subtitle">电脑配置和运行状态</p>
    </section>

    <div class="stat-grid">
      <div class="stat-card">
        <span>外部二进制</span>
        <strong>{{ healthyCount }} / {{ externalStore.health.length }}</strong>
      </div>
      <div class="stat-card">
        <span>MediaMTX</span>
        <strong>{{ mediamtxStore.status.active ? "运行中" : "未启动" }}</strong>
      </div>
      <div class="stat-card">
        <span>USB VCam</span>
        <strong>{{ usbStore.status.active ? "连接中" : "未连接" }}</strong>
      </div>
      <div class="stat-card">
        <span>FFmpeg</span>
        <strong>{{ ffmpegStore.status.active ? "推流中" : "待机" }}</strong>
      </div>
      <div class="stat-card">
        <span>CPU</span>
        <strong>{{ system.cpu_name || "检测中..." }}</strong>
      </div>
      <div class="stat-card">
        <span>内存</span>
        <strong>{{ system.total_memory_mb ? (system.total_memory_mb / 1024).toFixed(1) + " GB" : "检测中..." }}</strong>
      </div>
    </div>

    <section class="section">
      <h2>外部组件健康状况</h2>
      <div class="health-list">
        <div v-for="h in externalStore.health" :key="h.name" class="health-row">
          <span class="health-name">{{ h.name }}</span>
          <span :class="['badge', h.exists ? 'badge-success' : 'badge-danger']">
            {{ h.exists ? "就绪" : "缺失" }}
          </span>
          <span v-if="h.version" class="health-version">{{ h.version }}</span>
        </div>
      </div>
    </section>

    <section class="section two-col">
      <div class="card">
        <h3 class="card-title">快速开始</h3>
        <p style="color: var(--color-text-dim); margin-bottom: var(--spacing-md);">按顺序启动：</p>
        <ol class="steps">
          <li>启动 MediaMTX 流媒体网关 → 让 RTSP/RTMP/WebRTC 就绪</li>
          <li>插上 iPhone，在「USB VCam」页面连接</li>
          <li>在「智能体直播」配置好 AI 模型和人设</li>
          <li>输出到「采集卡」或直接推流到 RTMP</li>
        </ol>
        <div style="display: flex; gap: var(--spacing-md); margin-top: var(--spacing-md);">
          <button class="btn btn-primary" @click="router.push('/streaming')">去启动 MediaMTX</button>
          <button class="btn btn-secondary" @click="router.push('/usb')">去连接 USB VCam</button>
        </div>
      </div>

      <div class="card">
        <h3 class="card-title">本机系统</h3>
        <div class="sys-info">
          <div><span>主机名</span><strong>{{ system.hostname || "..." }}</strong></div>
          <div><span>CPU 核心</span><strong>{{ system.cpu_cores || "..." }}</strong></div>
          <div><span>GPU</span><strong>{{ system.gpu_name || "无 NVIDIA" }}</strong></div>
          <div><span>操作系统</span><strong>{{ system.os_version || "..." }}</strong></div>
        </div>
      </div>
    </section>
  </div>
</template>

<script setup lang="ts">
import { onMounted, reactive, computed } from "vue";
import { useRouter } from "vue-router";
import { invoke } from "@tauri-apps/api/core";
import { useExternalStore } from "../stores/external";
import { useUsbStore } from "../stores/usb";
import { useFfmpegStore } from "../stores/ffmpeg";
import { useMediamtxStore } from "../stores/mediamtx";

const router = useRouter();
const externalStore = useExternalStore();
const usbStore = useUsbStore();
const ffmpegStore = useFfmpegStore();
const mediamtxStore = useMediamtxStore();

const healthyCount = computed(() => externalStore.health.filter(h => h.exists).length);

const system = reactive({
  cpu_name: "", cpu_cores: 0, total_memory_mb: 0,
  gpu_name: "", gpu_memory_mb: 0, os_version: "", hostname: "",
});

async function loadSystem() {
  try {
    const p = await invoke<any>("auth_system_profile");
    Object.assign(system, p);
  } catch { /* ignore */ }
}

onMounted(() => {
  externalStore.load();
  usbStore.refresh();
  ffmpegStore.refresh();
  mediamtxStore.refresh();
  loadSystem();
});
</script>

<style scoped>
.page { max-width: 1200px; }
.section { margin-bottom: var(--spacing-xl); }
.section h1 { font-size: var(--font-size-2xl); margin: 0 0 4px 0; }
.section h2 { font-size: var(--font-size-xl); margin: 0 0 var(--spacing-md) 0; }
.section h3 { font-size: var(--font-size-lg); margin: 0; }
.subtitle { color: var(--color-text-dim); margin: 0; }
.two-col { display: grid; grid-template-columns: 1fr 1fr; gap: var(--spacing-lg); }

.health-list { display: flex; flex-direction: column; gap: 6px; }
.health-row {
  display: flex; align-items: center; gap: var(--spacing-md);
  padding: var(--spacing-sm) var(--spacing-md);
  background: var(--color-surface-2);
  border-radius: var(--radius-md);
}
.health-name { flex: 1; font-size: var(--font-size-sm); font-family: ui-monospace, monospace; }
.health-version { font-size: var(--font-size-xs); color: var(--color-text-dim); font-family: ui-monospace, monospace; }

.steps { padding-left: 20px; margin: 0; }
.steps li { margin-bottom: 6px; color: var(--color-text); font-size: var(--font-size-sm); }

.sys-info { display: flex; flex-direction: column; gap: 8px; }
.sys-info div { display: flex; justify-content: space-between; font-size: var(--font-size-sm); }
.sys-info span { color: var(--color-text-dim); }
.sys-info strong { font-family: ui-monospace, monospace; }
</style>
