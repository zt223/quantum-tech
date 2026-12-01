<template>
  <div class="page">
    <section class="section">
      <h1>流媒体网关</h1>
      <p class="subtitle">MediaMTX 本地 RTSP/RTMP/WebRTC 服务器</p>
    </section>

    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">MediaMTX 控制</h3>
      <div style="display: flex; gap: var(--spacing-md); margin-bottom: var(--spacing-md);">
        <button v-if="!mediamtxStore.status.active" class="btn btn-primary" @click="mediamtxStore.start()">
          启动 MediaMTX
        </button>
        <button v-else class="btn btn-danger" @click="mediamtxStore.stop()">
          停止 MediaMTX
        </button>
        <button class="btn btn-secondary" @click="mediamtxStore.refresh()">刷新状态</button>
        <span :class="['badge', mediamtxStore.status.active ? 'badge-success' : 'badge-muted']">
          {{ mediamtxStore.status.active ? "运行中" : "未启动" }}
        </span>
      </div>

      <div v-if="mediamtxStore.status.active" class="url-grid">
        <div class="url-card">
          <span>RTSP 地址</span>
          <code>{{ mediamtxStore.status.config ? `rtsp://127.0.0.1:${mediamtxStore.status.config.rtsp_port}/live/test` : "" }}</code>
          <button class="btn-ghost" @click="copy(rtspUrl)">复制</button>
        </div>
        <div class="url-card">
          <span>RTMP 地址</span>
          <code>{{ mediamtxStore.status.config ? `rtmp://127.0.0.1:${mediamtxStore.status.config.rtmp_port}/live/test` : "" }}</code>
          <button class="btn-ghost" @click="copy(rtmpUrl)">复制</button>
        </div>
        <div class="url-card">
          <span>WebRTC 预览</span>
          <code>{{ mediamtxStore.status.config ? `http://127.0.0.1:${mediamtxStore.status.config.webrtc_port}/` : "" }}</code>
          <button class="btn-ghost" @click="copy(webrtcUrl)">复制</button>
        </div>
        <div class="url-card">
          <span>HLS 回放</span>
          <code>{{ mediamtxStore.status.config ? `http://127.0.0.1:${mediamtxStore.status.config.hls_port}/live/test/index.m3u8` : "" }}</code>
          <button class="btn-ghost" @click="copy(hlsUrl)">复制</button>
        </div>
      </div>
    </div>

    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">FFmpeg 推流</h3>
      <div style="display: grid; grid-template-columns: 1fr 1fr; gap: var(--spacing-md); margin-bottom: var(--spacing-md);">
        <label>目标地址
          <input class="input" v-model="ffmpegParams.target_url" placeholder="rtsp://127.0.0.1:554/live/test" />
        </label>
        <label>协议
          <select class="input" v-model="ffmpegParams.protocol">
            <option value="rtsp">RTSP</option>
            <option value="rtmp">RTMP (抖音/小红书等)</option>
          </select>
        </label>
        <label>帧率
          <select class="input" v-model.number="ffmpegParams.frame_rate">
            <option :value="30">30 fps</option>
            <option :value="24">24 fps</option>
            <option :value="60">60 fps</option>
          </select>
        </label>
        <label>CRF 质量 (RTSP) / 码率 kbps (RTMP)
          <input class="input" type="number" v-model.number="ffmpegParams.video_crf" />
        </label>
      </div>

      <div style="display: flex; gap: var(--spacing-md);">
        <button v-if="!ffmpegStore.status.active" class="btn btn-primary" @click="startFfmpeg">
          开始推流
        </button>
        <button v-else class="btn btn-danger" @click="ffmpegStore.stop()">停止推流</button>
        <span :class="['badge', ffmpegStore.status.active ? 'badge-success' : 'badge-muted']">
          {{ ffmpegStore.status.active ? "推流中" : "待机" }}
        </span>
        <span v-if="ffmpegStore.status.last_error" class="ffmpeg-error">
          最近错误: {{ ffmpegStore.status.last_error }}
        </span>
      </div>
    </div>

    <div class="card">
      <h3 class="card-title">MediaMTX 配置预览</h3>
      <pre class="yaml-preview">{{ yamlPreview }}</pre>
    </div>
  </div>
</template>

<script setup lang="ts">
import { computed, reactive } from "vue";
import { useMediamtxStore } from "../stores/mediamtx";
import { useFfmpegStore } from "../stores/ffmpeg";

const mediamtxStore = useMediamtxStore();
const ffmpegStore = useFfmpegStore();

const ffmpegParams = reactive({
  target_url: "rtsp://127.0.0.1:554/live/test",
  protocol: "rtsp" as "rtsp" | "rtmp",
  frame_rate: 30,
  video_crf: 19,
  video_bitrate_kbps: 4000,
  maxrate_kbps: 4000,
  bufsize_kbps: 8000,
  width: 1080,
  height: 1920,
});

async function startFfmpeg() {
  await ffmpegStore.start({
    ...ffmpegParams,
    video_bitrate_kbps: ffmpegParams.protocol === "rtmp" ? ffmpegParams.video_bitrate_kbps : undefined,
  });
}

function copy(text: string) {
  navigator.clipboard.writeText(text);
}

const cfg = computed(() => mediamtxStore.status.config || mediamtxStore.config);
const rtspUrl = computed(() => `rtsp://127.0.0.1:${cfg.value.rtsp_port}/live/test`);
const rtmpUrl = computed(() => `rtmp://127.0.0.1:${cfg.value.rtmp_port}/live/test`);
const webrtcUrl = computed(() => `http://127.0.0.1:${cfg.value.webrtc_port}/`);
const hlsUrl = computed(() => `http://127.0.0.1:${cfg.value.hls_port}/live/test/index.m3u8`);

// Simple YAML preview based on Rust-side config strings
const yamlPreview = computed(() => `server:
  listen: "0.0.0.0:${cfg.value.rtsp_port}"
  protocols: [RTSP, RTMP, HLS, WebRTC]
paths:
  ${cfg.value.path_live_name}:
    source: ${cfg.value.path_live_source}
    sourceOnDemand: yes
webrtc:
  enable: yes
  address: ":${cfg.value.webrtc_port}"
rtmp:
  enable: yes
  address: ":${cfg.value.rtmp_port}"
hls:
  enable: yes
  address: ":${cfg.value.hls_port}"
api:
  enable: yes
  address: ":9997"`);
</script>

<style scoped>
.page { max-width: 1100px; }
.section h1 { font-size: var(--font-size-2xl); margin: 0 0 4px 0; }
.subtitle { color: var(--color-text-dim); margin: 0 0 var(--spacing-lg) 0; }
.url-grid { display: grid; grid-template-columns: 1fr 1fr; gap: var(--spacing-md); }
.url-card {
  background: var(--color-surface-2);
  border: 1px solid var(--color-border);
  border-radius: var(--radius-md);
  padding: var(--spacing-md);
  display: flex;
  flex-direction: column;
  gap: 6px;
}
.url-card span { font-size: var(--font-size-xs); color: var(--color-text-dim); }
.url-card code { font-family: ui-monospace, monospace; font-size: var(--font-size-sm); color: var(--color-accent); word-break: break-all; }
.ffmpeg-error { font-size: var(--font-size-xs); color: var(--color-danger); }
.yaml-preview {
  margin: 0; padding: var(--spacing-md);
  background: var(--color-bg); border: 1px solid var(--color-border);
  border-radius: var(--radius-md);
  font-family: ui-monospace, monospace; font-size: var(--font-size-xs);
  color: var(--color-text-dim);
  white-space: pre-wrap; word-break: break-all;
}
.btn-ghost { font-size: var(--font-size-xs); color: var(--color-accent); align-self: flex-end; }
.btn-ghost:hover { text-decoration: underline; }
</style>
