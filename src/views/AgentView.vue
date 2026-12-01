<template>
  <div class="page">
    <section class="section">
      <h1>AI 智能体直播</h1>
      <p class="subtitle">配置人设 + 素材 + 输出目标，一键启动无人直播</p>
    </section>

    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">人设与输出风格</h3>
      <label class="form-label">
        智能体名字
        <input class="input" v-model="agent.name" placeholder="例如：小量子" />
      </label>
      <label class="form-label">
        人设提示词 (Persona)
        <textarea class="input textarea" v-model="agent.persona" rows="4"
          placeholder="你是一个活泼的电商主播，擅长热情讲解商品，引导观众下单..." />
      </label>
      <label class="form-label">
        开场欢迎语
        <input class="input" v-model="agent.greeting" placeholder="大家好！欢迎来到量子科技直播间～" />
      </label>
      <label class="form-label">
        结束语
        <input class="input" v-model="agent.closing" placeholder="感谢大家的支持，明天同一时间见！" />
      </label>
    </div>

    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">运行模式</h3>
      <div class="mode-grid">
        <label :class="['mode-card', { active: agent.mode === 'auto' }]" @click="agent.mode = 'auto'">
          <span class="mode-icon">🤖</span>
          <strong>全自动循环</strong>
          <p>LLM 自动生成话术，TTS 合成，无缝循环播放</p>
        </label>
        <label :class="['mode-card', { active: agent.mode === 'manual' }]" @click="agent.mode = 'manual'">
          <span class="mode-icon">✍️</span>
          <strong>手动脚本</strong>
          <p>提前写好逐句台词，逐句播放，适合有精准脚本的场景</p>
        </label>
        <label :class="['mode-card', { active: agent.mode === 'product' }]" @click="agent.mode = 'product'">
          <span class="mode-icon">🛍️</span>
          <strong>商品讲解</strong>
          <p>导入商品列表，按顺序讲解，支持弹幕互动切换商品</p>
        </label>
      </div>
    </div>

    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">实时弹幕互动</h3>
      <label class="form-label">
        弹幕关键词 → 预录语音映射
        <div class="danmaku-rules">
          <div v-for="(rule, i) in agent.danmaku_rules" :key="i" class="rule-row">
            <input class="input sm" v-model="rule.keywords" placeholder="关键词，逗号分隔" />
            <input class="input sm" v-model="rule.text" placeholder="回复文本" />
            <button class="btn-ghost-danger" @click="agent.danmaku_rules.splice(i, 1)">删除</button>
          </div>
          <button class="btn btn-secondary" @click="agent.danmaku_rules.push({ keywords: '', text: '' })">+ 添加规则</button>
        </div>
      </label>
    </div>

    <div class="card">
      <h3 class="card-title">直播控制</h3>
      <div style="display: flex; gap: var(--spacing-md); margin-bottom: var(--spacing-md);">
        <button class="btn btn-primary" @click="startLive">▶ 开始直播</button>
        <button class="btn btn-danger" @click="stopLive">■ 停止</button>
        <span :class="['badge', liveActive ? 'badge-success' : 'badge-muted']">
          {{ liveActive ? "直播中" : "待机" }}
        </span>
      </div>
      <div v-if="liveActive" class="live-stats">
        <div>已播：{{ elapsed }}</div>
        <div>播放条目：{{ playedItems }}</div>
        <div>弹幕回复：{{ danmakuReplies }}</div>
      </div>
    </div>
  </div>
</template>

<script setup lang="ts">
import { reactive, ref, onMounted, onUnmounted } from "vue";

interface DanmakuRule { keywords: string; text: string; }

const agent = reactive({
  name: "小量子",
  persona: "你是一个专业、热情的AI直播助手。用活泼自然的语气与观众互动，快速回复弹幕。",
  greeting: "大家好！欢迎来到量子科技直播间～",
  closing: "感谢大家的支持！点个关注明天见～",
  mode: "auto" as "auto" | "manual" | "product",
  danmaku_rules: [
    { keywords: "价格,多少钱", text: "这款产品现在只要 99 元，性价比超高！" },
    { keywords: "怎么买,链接", text: "点击下方小黄车直接购买，数量有限哦～" },
    { keywords: "在吗,你好", text: "在的在的！欢迎新朋友～" },
  ] as DanmakuRule[],
});

const liveActive = ref(false);
const playedItems = ref(0);
const danmakuReplies = ref(0);
const startTs = ref(0);
const elapsed = ref("00:00:00");
let timer: number | null = null;

function startLive() {
  liveActive.value = true;
  startTs.value = Date.now();
  timer = window.setInterval(() => {
    const s = Math.floor((Date.now() - startTs.value) / 1000);
    const h = String(Math.floor(s / 3600)).padStart(2, "0");
    const m = String(Math.floor((s % 3600) / 60)).padStart(2, "0");
    const sec = String(s % 60).padStart(2, "0");
    elapsed.value = `${h}:${m}:${sec}`;
  }, 1000);
}

function stopLive() {
  liveActive.value = false;
  if (timer) { window.clearInterval(timer); timer = null; }
}

onUnmounted(stopLive);
</script>

<style scoped>
.page { max-width: 1100px; }
.section h1 { font-size: var(--font-size-2xl); margin: 0 0 4px 0; }
.subtitle { color: var(--color-text-dim); margin: 0 0 var(--spacing-lg) 0; }

.form-label { display: flex; flex-direction: column; gap: 6px; margin-bottom: var(--spacing-md); font-size: var(--font-size-sm); color: var(--color-text-dim); }
.textarea { resize: vertical; min-height: 80px; }

.mode-grid { display: grid; grid-template-columns: repeat(3, 1fr); gap: var(--spacing-md); }
.mode-card {
  padding: var(--spacing-md); background: var(--color-surface-2);
  border: 2px solid var(--color-border); border-radius: var(--radius-md);
  cursor: pointer; display: flex; flex-direction: column; gap: 6px;
  transition: all 0.15s;
}
.mode-card:hover { border-color: var(--color-primary); }
.mode-card.active { border-color: var(--color-primary); box-shadow: 0 0 0 3px var(--color-primary-glow); }
.mode-icon { font-size: 28px; }
.mode-card strong { color: var(--color-text); font-size: var(--font-size-sm); }
.mode-card p { color: var(--color-text-dim); font-size: var(--font-size-xs); margin: 0; }

.danmaku-rules { display: flex; flex-direction: column; gap: var(--spacing-sm); }
.rule-row { display: grid; grid-template-columns: 1fr 1fr auto; gap: var(--spacing-sm); align-items: center; }
.input.sm { font-size: var(--font-size-sm); }
.btn-ghost-danger { color: var(--color-danger); font-size: var(--font-size-xs); padding: 4px 8px; }
.btn-ghost-danger:hover { background: rgba(239,68,68,0.1); border-radius: var(--radius-sm); }

.live-stats { display: flex; gap: var(--spacing-lg); font-size: var(--font-size-sm); color: var(--color-text-dim); font-family: ui-monospace, monospace; }
</style>
