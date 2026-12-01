<template>
  <div class="page">
    <section class="section">
      <h1>实时语音识别</h1>
      <p class="subtitle">本地 Whisper.cpp 推理，无网络依赖</p>
    </section>

    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">Whisper 配置</h3>
      <div class="config-grid">
        <label>模型
          <select class="input" v-model="config.model">
            <option value="base">base (~74MB)</option>
            <option value="small">small (~244MB)</option>
            <option value="medium">medium (~769MB)</option>
          </select>
        </label>
        <label>语言
          <select class="input" v-model="config.language">
            <option value="zh">中文</option>
            <option value="en">英文</option>
            <option value="auto">自动检测</option>
          </select>
        </label>
        <label>线程数
          <input class="input" type="number" v-model.number="config.threads" min="1" max="8" />
        </label>
      </div>
      <p class="hint">whisper-cli 版本: {{ whisperVersion || "检测中..." }}</p>
      <button class="btn btn-secondary" @click="loadVersion">检测 whisper-cli</button>
    </div>

    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">文件转写</h3>
      <input type="file" accept="audio/*,video/*" @change="onFileSelect" />
      <div v-if="inputFile" style="margin-top: var(--spacing-md); display: flex; gap: var(--spacing-md); align-items: center;">
        <span>{{ inputFile.name }} ({{ (inputFile.size / 1024 / 1024).toFixed(1) }} MB)</span>
        <button class="btn btn-primary" @click="transcribe" :disabled="transcribing">
          {{ transcribing ? `转写中 ${progress}%` : "开始转写" }}
        </button>
      </div>
    </div>

    <div v-if="result" class="card">
      <h3 class="card-title">转写结果 ({{ (result.processing_time_ms / 1000).toFixed(1) }}s)</h3>
      <div class="result-text">{{ result.full_text }}</div>

      <h4 style="margin-top: var(--spacing-md); font-size: var(--font-size-sm); color: var(--color-text-dim);">分段</h4>
      <div class="segments">
        <div v-for="(seg, i) in result.segments" :key="i" class="seg">
          <span class="seg-time">[{{ fmtTime(seg.start) }} - {{ fmtTime(seg.end) }}]</span>
          <span class="seg-text">{{ seg.text }}</span>
        </div>
      </div>
    </div>
  </div>
</template>

<script setup lang="ts">
import { ref, reactive } from "vue";
import { invoke } from "@tauri-apps/api/core";

const config = reactive({ model: "base", language: "zh", threads: 4 });
const whisperVersion = ref("");
const inputFile = ref<File | null>(null);
const transcribing = ref(false);
const progress = ref(0);

interface WhisperSeg { start: number; end: number; text: string }
interface WhisperRes { full_text: string; segments: WhisperSeg[]; processing_time_ms: number }
const result = ref<WhisperRes | null>(null);

function onFileSelect(e: Event) {
  const f = (e.target as HTMLInputElement).files?.[0];
  if (f) inputFile.value = f;
}

async function loadVersion() {
  try { whisperVersion.value = await invoke<string>("whisper_version"); } catch {}
}

async function transcribe() {
  if (!inputFile.value) return;
  transcribing.value = true;
  try {
    result.value = await invoke<WhisperRes>("whisper_transcribe_file", {
      req: {
        input_path: inputFile.value.name, // need proper file path in production
        language: config.language === "auto" ? undefined : config.language,
        threads: config.threads,
      },
    });
  } catch (e: any) {
    alert(`转写失败: ${e.message}`);
  } finally {
    transcribing.value = false;
  }
}

function fmtTime(sec: number) {
  const m = Math.floor(sec / 60);
  const s = (sec % 60).toFixed(1);
  return `${m}:${s.padStart(4, "0")}`;
}
</script>

<style scoped>
.page { max-width: 900px; }
.section h1 { font-size: var(--font-size-2xl); margin: 0 0 4px 0; }
.subtitle { color: var(--color-text-dim); margin: 0 0 var(--spacing-lg) 0; }
.config-grid { display: grid; grid-template-columns: 1fr 1fr 1fr; gap: var(--spacing-md); }
.config-grid label { display: flex; flex-direction: column; gap: 6px; font-size: var(--font-size-sm); color: var(--color-text-dim); }
.hint { font-size: var(--font-size-xs); color: var(--color-text-dim); margin: var(--spacing-sm) 0; font-family: ui-monospace, monospace; }
.result-text {
  font-size: var(--font-size-md); line-height: 1.8;
  padding: var(--spacing-md); background: var(--color-surface-2);
  border-radius: var(--radius-md); border: 1px solid var(--color-border);
  white-space: pre-wrap;
}
.segments { display: flex; flex-direction: column; gap: 4px; max-height: 400px; overflow-y: auto; }
.seg { display: grid; grid-template-columns: 140px 1fr; gap: var(--spacing-sm); padding: 4px 8px; font-size: var(--font-size-sm); }
.seg-time { color: var(--color-accent); font-family: ui-monospace, monospace; font-size: var(--font-size-xs); }
.seg-text { color: var(--color-text); }
</style>
