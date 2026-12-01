<template>
  <div class="page">
    <section class="section">
      <h1>弹幕互动</h1>
      <p class="subtitle">连接抖音/小红书/快手弹幕流，关键词自动语音回复</p>
    </section>

    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">弹幕源</h3>
      <div class="source-selector">
        <label :class="['src-card', { active: source === 'douyin' }]" @click="source = 'douyin'">
          <span class="src-icon">🎵</span>
          <strong>抖音百应 API</strong>
          <span class="src-desc">buyin.jinritemai.com 官方 API，需扫码登录</span>
        </label>
        <label :class="['src-card', { active: source === 'websocket' }]" @click="source = 'websocket'">
          <span class="src-icon">🔌</span>
          <strong>WebSocket 网关</strong>
          <span class="src-desc">接入第三方弹幕推流服务</span>
        </label>
        <label :class="['src-card', { active: source === 'test' }]" @click="source = 'test'">
          <span class="src-icon">🧪</span>
          <strong>测试模式</strong>
          <span class="src-desc">模拟弹幕，直接本地测试回复逻辑</span>
        </label>
      </div>

      <div v-if="source === 'websocket'" style="margin-top: var(--spacing-md);">
        <label class="form-label">
          WebSocket URL
          <input class="input" v-model="wsUrl" placeholder="wss://..." />
        </label>
      </div>
    </div>

    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">弹幕队列 (实时)</h3>
      <div class="queue-list">
        <div v-for="(m, i) in queue" :key="i" class="queue-item">
          <span class="nickname">{{ m.nickname }}</span>
          <span class="text">{{ m.text }}</span>
          <span class="match" v-if="m.match">→ {{ m.match }}</span>
          <button class="btn-ghost-danger" @click="queue.splice(i, 1)">✕</button>
        </div>
        <div v-if="queue.length === 0" class="empty">等待弹幕...</div>
      </div>
    </div>

    <div class="card">
      <h3 class="card-title">测试弹幕输入</h3>
      <div style="display: flex; gap: var(--spacing-md);">
        <input class="input" v-model="testNick" placeholder="昵称" style="width: 120px;" />
        <input class="input" v-model="testText" placeholder="弹幕内容..." @keyup.enter="addTest" />
        <button class="btn btn-primary" @click="addTest">注入</button>
      </div>
    </div>
  </div>
</template>

<script setup lang="ts">
import { reactive, ref } from "vue";

const source = ref("douyin");
const wsUrl = ref("");
const testNick = ref("测试用户");
const testText = ref("价格多少？");

const queue = reactive<{ nickname: string; text: string; match?: string }[]>([
  { nickname: "小明爱购物", text: "价格多少？", match: "这款产品现在只要 99 元" },
  { nickname: "路过的张三", text: "主播在吗" },
]);

function addTest() {
  if (!testText.value.trim()) return;
  // Simple keyword matching
  const matchMap = [
    { kw: ["价格", "多少钱", "多少米"], reply: "这款产品现在只要 99 元，性价比超高！" },
    { kw: ["链接", "在哪买", "怎么买"], reply: "点击下方小黄车直接购买～" },
    { kw: ["在吗", "你好", "主播"], reply: "在的在的！欢迎新朋友～" },
  ];
  let match = undefined as string | undefined;
  for (const { kw, reply } of matchMap) {
    if (kw.some(k => testText.value.includes(k))) { match = reply; break; }
  }
  queue.unshift({ nickname: testNick.value, text: testText.value, match });
  testText.value = "";
}
</script>

<style scoped>
.page { max-width: 1000px; }
.section h1 { font-size: var(--font-size-2xl); margin: 0 0 4px 0; }
.subtitle { color: var(--color-text-dim); margin: 0 0 var(--spacing-lg) 0; }

.source-selector { display: grid; grid-template-columns: repeat(3, 1fr); gap: var(--spacing-md); }
.src-card {
  padding: var(--spacing-md); background: var(--color-surface-2);
  border: 2px solid var(--color-border); border-radius: var(--radius-md);
  cursor: pointer; display: flex; flex-direction: column; gap: 4px;
  transition: all 0.15s;
}
.src-card:hover { border-color: var(--color-primary); }
.src-card.active { border-color: var(--color-primary); box-shadow: 0 0 0 3px var(--color-primary-glow); }
.src-icon { font-size: 24px; }
.src-card strong { font-size: var(--font-size-sm); color: var(--color-text); }
.src-desc { font-size: var(--font-size-xs); color: var(--color-text-dim); }

.form-label { display: flex; flex-direction: column; gap: 6px; font-size: var(--font-size-sm); color: var(--color-text-dim); }

.queue-list {
  display: flex; flex-direction: column; gap: 4px;
  max-height: 300px; overflow-y: auto;
}
.queue-item {
  display: grid; grid-template-columns: auto 1fr auto auto; gap: var(--spacing-sm);
  align-items: center; padding: 8px 12px;
  background: var(--color-surface-2); border-radius: var(--radius-md);
  font-size: var(--font-size-sm);
}
.queue-item .nickname { color: var(--color-accent); font-family: ui-monospace, monospace; }
.queue-item .text { color: var(--color-text); }
.queue-item .match { color: var(--color-success); font-family: ui-monospace, monospace; font-size: var(--font-size-xs); }
.btn-ghost-danger { color: var(--color-danger); padding: 2px 6px; font-size: var(--font-size-xs); }
.btn-ghost-danger:hover { background: rgba(239,68,68,0.1); border-radius: 4px; }

.empty { padding: var(--spacing-lg); text-align: center; color: var(--color-text-dim); font-size: var(--font-size-sm); }
</style>
