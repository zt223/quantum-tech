<template>
  <div class="page">
    <section class="section">
      <h1>设置</h1>
      <p class="subtitle">AI 模型、卡密、路径等</p>
    </section>

    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">机器指纹</h3>
      <p class="hint">用于卡密绑定的硬件哈希，重装系统/换硬件会变更</p>
      <code class="mono-block">{{ machineHash || "检测中..." }}</code>
    </div>

    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">外部组件路径</h3>
      <div v-if="externalStore.paths" class="path-list">
        <div class="path-row"><span>FFmpeg</span><code>{{ externalStore.paths.ffmpeg }}</code></div>
        <div class="path-row"><span>FFprobe</span><code>{{ externalStore.paths.ffprobe }}</code></div>
        <div class="path-row"><span>MediaMTX</span><code>{{ externalStore.paths.mediamtx }}</code></div>
        <div class="path-row"><span>Whisper CLI</span><code>{{ externalStore.paths.whisper }}</code></div>
        <div class="path-row"><span>Whisper 模型</span><code>{{ externalStore.paths.whisper_model }}</code></div>
      </div>
    </div>

    <div class="card">
      <h3 class="card-title">构建信息</h3>
      <div class="build-info">
        <div><span>产品</span><strong>量子科技</strong></div>
        <div><span>版本</span><strong>v0.1.0-beta</strong></div>
        <div><span>技术栈</span><strong>Tauri (Rust) + Vue 3 + Pinia</strong></div>
        <div><span>外部依赖</span><strong>FFmpeg / MediaMTX / whisper.cpp</strong></div>
      </div>
    </div>
  </div>
</template>

<script setup lang="ts">
import { ref, onMounted } from "vue";
import { invoke } from "@tauri-apps/api/core";
import { useExternalStore } from "../stores/external";

const externalStore = useExternalStore();
const machineHash = ref("");

async function loadHash() {
  try { machineHash.value = await invoke<string>("auth_machine_hash"); } catch {}
}

onMounted(async () => {
  await externalStore.load();
  await loadHash();
});
</script>

<style scoped>
.page { max-width: 900px; }
.section h1 { font-size: var(--font-size-2xl); margin: 0 0 4px 0; }
.subtitle { color: var(--color-text-dim); margin: 0 0 var(--spacing-lg) 0; }
.hint { font-size: var(--font-size-xs); color: var(--color-text-dim); margin-bottom: var(--spacing-md); }
.mono-block { display: block; padding: var(--spacing-md); background: var(--color-bg); border: 1px solid var(--color-border); border-radius: var(--radius-md); font-family: ui-monospace, monospace; font-size: var(--font-size-sm); color: var(--color-accent); word-break: break-all; }

.path-list { display: flex; flex-direction: column; gap: 4px; }
.path-row { display: grid; grid-template-columns: 100px 1fr; gap: var(--spacing-md); font-size: var(--font-size-sm); padding: 6px 0; border-bottom: 1px solid var(--color-border); }
.path-row:last-child { border-bottom: none; }
.path-row span { color: var(--color-text-dim); }
.path-row code { font-family: ui-monospace, monospace; font-size: var(--font-size-xs); color: var(--color-text); word-break: break-all; }

.build-info { display: flex; flex-direction: column; gap: 8px; }
.build-info div { display: grid; grid-template-columns: 120px 1fr; font-size: var(--font-size-sm); padding: 6px 0; border-bottom: 1px solid var(--color-border); }
.build-info div:last-child { border-bottom: none; }
.build-info span { color: var(--color-text-dim); }
.build-info strong { font-family: ui-monospace, monospace; }
</style>
