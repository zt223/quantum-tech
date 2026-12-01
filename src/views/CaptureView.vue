<template>
  <div class="page">
    <section class="section">
      <h1>采集卡输入</h1>
      <p class="subtitle">电脑端直接接入采集卡，同时输出到 USB VCam 和流媒体</p>
    </section>

    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">采集卡/摄像头源</h3>
      <p class="hint">使用 Electron desktopCapturer 或 Tauri 原生枚举设备。当前先列出音频输入设备。</p>

      <button class="btn btn-primary" @click="listSources" :disabled="scanning">
        {{ scanning ? "枚举中..." : "刷新设备列表" }}
      </button>

      <div v-if="sources.length" class="source-grid">
        <div v-for="(s, i) in sources" :key="i" class="source-card">
          <strong>{{ s.name }}</strong>
          <span class="badge">{{ s.kind }}</span>
        </div>
      </div>
    </div>

    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">预览输出</h3>
      <div class="preview-area">
        <video ref="previewEl" autoplay playsinline muted></video>
        <div v-if="!previewStream" class="preview-placeholder">
          选择采集源后点击「开始预览」
        </div>
      </div>
      <div style="display: flex; gap: var(--spacing-md); margin-top: var(--spacing-md);">
        <button class="btn btn-primary" @click="startPreview" :disabled="!selectedSource">
          开始预览
        </button>
        <button class="btn btn-danger" @click="stopPreview" :disabled="!previewStream">
          停止预览
        </button>
      </div>
    </div>

    <div class="card">
      <h3 class="card-title">输出目标</h3>
      <p class="hint">勾选同时输出到：</p>
      <div class="checkbox-list">
        <label><input type="checkbox" v-model="outputs.mediamtx" /> MediaMTX RTSP/RTMP</label>
        <label><input type="checkbox" v-model="outputs.usb_vcam" /> USB VCam (iPhone)</label>
        <label><input type="checkbox" v-model="outputs.file" /> 本地录制</label>
      </div>
      <div style="margin-top: var(--spacing-md);">
        <button class="btn btn-primary" :disabled="!previewStream">一键开播</button>
      </div>
    </div>
  </div>
</template>

<script setup lang="ts">
import { ref, reactive } from "vue";

interface Source { name: string; kind: string }

const sources = ref<Source[]>([]);
const scanning = ref(false);
const selectedSource = ref<string | null>(null);
const previewEl = ref<HTMLVideoElement | null>(null);
const previewStream = ref<MediaStream | null>(null);

const outputs = reactive({ mediamtx: true, usb_vcam: true, file: false });

async function listSources() {
  scanning.value = true;
  // In Tauri, we'd use: getCurrentWebview().window().media().enumerate_cameras()
  // or Electron-style desktopCapturer via IPC. For now, list microphones as demo.
  try {
    const devs = await navigator.mediaDevices.enumerateDevices();
    sources.value = devs
      .filter(d => d.kind === "audioinput" || d.kind === "videoinput")
      .map(d => ({ name: d.label || `(${d.kind})`, kind: d.kind }));
  } catch {}
  scanning.value = false;
}

async function startPreview() {
  try {
    const stream = await navigator.mediaDevices.getUserMedia({
      video: true, audio: true,
    });
    previewStream.value = stream;
    if (previewEl.value) previewEl.value.srcObject = stream;
  } catch (e: any) {
    alert(`获取媒体失败: ${e.message}`);
  }
}

function stopPreview() {
  previewStream.value?.getTracks().forEach(t => t.stop());
  previewStream.value = null;
  if (previewEl.value) previewEl.value.srcObject = null;
}
</script>

<style scoped>
.page { max-width: 1000px; }
.section h1 { font-size: var(--font-size-2xl); margin: 0 0 4px 0; }
.subtitle { color: var(--color-text-dim); margin: 0 0 var(--spacing-lg) 0; }
.hint { color: var(--color-text-dim); font-size: var(--font-size-sm); }

.source-grid {
  display: grid; grid-template-columns: repeat(auto-fit, minmax(220px, 1fr));
  gap: var(--spacing-md); margin-top: var(--spacing-md);
}
.source-card {
  padding: var(--spacing-md); background: var(--color-surface-2);
  border: 1px solid var(--color-border); border-radius: var(--radius-md);
  display: flex; flex-direction: column; gap: 4px; cursor: pointer;
}
.source-card:hover { border-color: var(--color-primary); }
.source-card strong { font-size: var(--font-size-sm); }

.preview-area {
  width: 100%; aspect-ratio: 16/9;
  background: #000; border: 1px solid var(--color-border); border-radius: var(--radius-md);
  overflow: hidden; position: relative; display: flex; align-items: center; justify-content: center;
}
.preview-area video { width: 100%; height: 100%; object-fit: contain; }
.preview-placeholder { color: var(--color-text-dim); font-size: var(--font-size-sm); }

.checkbox-list { display: flex; flex-direction: column; gap: var(--spacing-sm); }
.checkbox-list label { display: flex; align-items: center; gap: var(--spacing-sm); cursor: pointer; font-size: var(--font-size-sm); }
.checkbox-list input[type="checkbox"] { width: 16px; height: 16px; accent-color: var(--color-primary); }
</style>
