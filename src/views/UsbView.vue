<template>
  <div class="page">
    <section class="section">
      <h1>USB VCam 注入</h1>
      <p class="subtitle">连接 iPhone，把电脑画面通过数据线注入到手机相机</p>
    </section>

    <!-- 顶部一句话状态：现在到底在推什么 -->
    <div :class="['run-banner', runState.cls]">
      <span class="run-dot"></span>
      <div class="run-text">
        <strong>{{ runState.title }}</strong>
        <span>{{ runState.detail }}</span>
      </div>
      <button
        v-if="usbStore.captureStatus.active"
        class="btn btn-danger" @click="usbStore.captureStop()"
      >⏹ 停止推流</button>
    </div>

    <!-- 步骤 1：设备连接 -->
    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">① 设备发现与连接</h3>
      <div style="display: flex; gap: var(--spacing-md); margin-bottom: var(--spacing-md);">
        <button class="btn btn-primary" @click="loadDevices" :disabled="scanning">
          {{ scanning ? "扫描中..." : "刷新设备" }}
        </button>
      </div>

      <div v-if="usbStore.devices.length === 0" class="empty">
        未检测到 USB 设备。请确认：<br>
        1. iPhone 通过数据线连接电脑<br>
        2. iPhone 上已安装注入版抖音并打开过一次<br>
        3. 在 iPhone 上信任此电脑
      </div>

      <div v-else class="device-list">
        <div
          v-for="d in usbStore.devices"
          :key="d.device_id"
          :class="['device-row', { selected: usbStore.selectedDeviceId === d.device_id }]"
          @click="selectedDeviceId = d.device_id"
        >
          <div class="device-icon">📱</div>
          <div class="device-info">
            <div class="device-serial">{{ d.serial || "未知设备" }}</div>
            <div class="device-meta">
              {{ d.connection_type === "WiFi" ? "WiFi" : "USB" }} ·
              PID {{ d.product_id.toString(16).toUpperCase() }} ·
              VID {{ d.vendor_id.toString(16).toUpperCase() }}
            </div>
          </div>
          <button
            v-if="usbStore.status.active && usbStore.selectedDeviceId === d.device_id"
            class="btn btn-danger" @click.stop="stopSession"
          >停止</button>
          <button
            v-else class="btn btn-primary" @click.stop="startSession(d.device_id)"
            :disabled="usbStore.status.active"
          >连接</button>
        </div>
      </div>

      <div v-if="usbStore.status.active" class="handshake-ok">
        ✅ 已连接 · Generation {{ usbStore.status.generation }} · 已发 {{ usbStore.status.frames_sent }} 帧
      </div>
    </div>

    <!-- 步骤 2：画面来源 -->
    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">② 画面来源</h3>
      <p class="hint">选择一路画面，编码后通过数据线推到手机。手机上的抖音/直播 App 会直接使用这路画面。</p>

      <div class="source-tabs">
        <button
          v-for="s in sourceTabs"
          :key="s.value"
          :class="['source-tab', { active: config.source === s.value }]"
          @click="config.source = s.value"
          :disabled="usbStore.captureStatus.active"
        >{{ s.label }}</button>
      </div>

      <!-- 摄像头 -->
      <div v-if="config.source === 'camera'" class="source-config">
        <div style="display: flex; gap: var(--spacing-md); align-items: center;">
          <select v-model="config.device" class="wide-select" :disabled="usbStore.captureStatus.active">
            <option value="" disabled>选择摄像头 / 采集卡</option>
            <option v-for="d in usbStore.captureDevices.filter(x => x.kind === 'video')" :key="d.name" :value="d.name">
              {{ d.name }}
            </option>
          </select>
          <button class="btn btn-secondary" @click="loadCaptureDevices" :disabled="usbStore.captureStatus.active">
            刷新设备
          </button>
        </div>
        <p v-if="!usbStore.captureDevices.length" class="hint">
          点「刷新设备」枚举摄像头。若列表为空，确认设备已插好、未被其他程序独占。
        </p>
      </div>

      <!-- 屏幕 -->
      <div v-else-if="config.source === 'desktop'" class="source-config">
        <p class="hint">捕获整个 Windows 桌面。先把要推的画面（视频/直播窗口）摆在屏幕上，再开始推流。</p>
      </div>

      <!-- 本地文件 -->
      <div v-else-if="config.source === 'file'" class="source-config">
        <div style="display: flex; gap: var(--spacing-sm); align-items: center;">
          <input v-model="config.device" class="wide-input" placeholder="点击下方「选择视频」浏览本地文件"
                 :disabled="usbStore.captureStatus.active" readonly />
          <button class="btn btn-secondary" @click="pickVideoFile" :disabled="usbStore.captureStatus.active">
            📁 选择视频
          </button>
        </div>
        <p class="hint">循环播放该文件并推流，适合自检和无人直播。支持 mp4 / mov / mkv / webm / avi。</p>
      </div>

      <!-- RTSP -->
      <div v-else-if="config.source === 'rtsp'" class="source-config">
        <input v-model="config.device" class="wide-input" placeholder="rtsp://127.0.0.1:554/live/test"
               :disabled="usbStore.captureStatus.active" />
        <p class="hint">配合「直播网关」页的 MediaMTX 使用，可接 OBS 推流。</p>
      </div>

      <!-- 声音来源 -->
      <div class="audio-section" style="margin-top: var(--spacing-lg);">
        <div class="audio-title">🔊 声音来源</div>
        <div class="audio-row">
          <label class="audio-label">音频
            <select v-model="config.audioSource" :disabled="usbStore.captureStatus.active">
              <option value="off">不推声音</option>
              <option value="mic">麦克风 / 虚拟声卡</option>
              <option value="follow">跟随画面</option>
            </select>
          </label>

          <label v-if="config.audioSource === 'mic'" class="audio-label" style="flex: 1;">
            设备
            <select v-model="config.audioDevice" :disabled="usbStore.captureStatus.active">
              <option value="" disabled>选择麦克风 / 虚拟声卡</option>
              <option v-for="d in usbStore.captureDevices.filter(x => x.kind === 'audio')" :key="d.name" :value="d.name">
                {{ d.name }}
              </option>
            </select>
          </label>
          <button
            v-if="config.audioSource === 'mic'"
            class="btn btn-secondary" @click="loadCaptureDevices"
            :disabled="usbStore.captureStatus.active"
          >刷新设备</button>
        </div>
        <p class="hint">
          「跟随画面」：本地视频/RTSP 直接取同一路音轨；屏幕/摄像头则取默认麦克风。
          「麦克风」可手动选虚拟声卡（如 VB-Audio）把电脑内部声音也推过去。
        </p>
      </div>

      <div style="display: flex; gap: var(--spacing-md); margin-top: var(--spacing-lg); align-items: center;">
        <button
          v-if="!usbStore.captureStatus.active"
          class="btn btn-primary btn-lg" @click="startCapture"
          :disabled="!usbStore.status.active || !canStart"
        >▶ 开始推流</button>
        <button v-else class="btn btn-danger btn-lg" @click="usbStore.captureStop()">⏹ 停止推流</button>
        <span v-if="!usbStore.status.active" class="hint warn">请先连接上方 iPhone</span>
        <span v-else-if="!canStart" class="hint warn">还没选素材（{{ config.source === "file" ? "点「选择视频」" : "选一下设备" }}）</span>
      </div>

      <!-- 编码参数：调好一次就不用动，收起来免得干扰 -->
      <details class="advanced">
        <summary>高级设置（分辨率 / 帧率 / 码率）</summary>
        <div class="config-grid" style="margin-top: var(--spacing-md);">
          <label>分辨率
            <select v-model="config.resolution" :disabled="usbStore.captureStatus.active">
              <option value="720x1280">720×1280 (竖屏·相机原生)</option>
              <option value="1080x1920">1080×1920 (竖屏)</option>
              <option value="1920x1080">1920×1080 (横屏)</option>
            </select>
          </label>
          <label>帧率
            <select v-model.number="config.fps" :disabled="usbStore.captureStatus.active">
              <option :value="30">30 fps</option>
              <option :value="24">24 fps</option>
              <option :value="60">60 fps</option>
            </select>
          </label>
          <label>码率 (kbps)
            <input type="number" v-model.number="config.bitrate" min="1000" step="500"
                   :disabled="usbStore.captureStatus.active" />
          </label>
        </div>
        <p class="hint" style="margin-top: 10px;">
          默认 720×1280 / 30fps / 6000kbps 与抖音相机原生一致，不需要改。改大了手机会更吃内存。
        </p>
      </details>
    </div>

    <!-- 步骤 3：状态 -->
    <div v-if="usbStore.status.active || usbStore.captureStatus.active" class="card">
      <h3 class="card-title">③ 会话状态</h3>
      <div class="stat-grid">
        <div class="stat-card"><span>Generation</span><strong>{{ usbStore.status.generation }}</strong></div>
        <div class="stat-card"><span>Sequence</span><strong>{{ usbStore.status.last_sequence }}</strong></div>
        <div class="stat-card"><span>USB 已发帧</span><strong>{{ usbStore.status.frames_sent.toLocaleString() }}</strong></div>
        <div class="stat-card"><span>USB 已发字节</span><strong>{{ (usbStore.status.bytes_sent / 1024 / 1024).toFixed(1) }} MB</strong></div>
      </div>
      <div v-if="usbStore.captureStatus.active" class="stat-grid" style="margin-top: var(--spacing-md);">
        <div class="stat-card"><span>画面来源</span><strong>{{ sourceLabel }}</strong></div>
        <div class="stat-card"><span>采集帧数</span><strong>{{ usbStore.captureStatus.frames_sent.toLocaleString() }}</strong></div>
        <div class="stat-card"><span>实际帧率</span><strong>{{ usbStore.captureStatus.fps_actual.toFixed(1) }} fps</strong></div>
        <div class="stat-card"><span>运行时长</span><strong>{{ usbStore.captureStatus.elapsed_sec.toFixed(0) }} s</strong></div>
      </div>
      <div v-if="usbStore.captureStatus.active && usbStore.captureStatus.audio_active" class="stat-grid" style="margin-top: var(--spacing-md);">
        <div class="stat-card"><span>声音来源</span><strong>{{ audioSourceLabel }}</strong></div>
        <div class="stat-card"><span>已推音频包</span><strong>{{ usbStore.captureStatus.audio_packets_sent.toLocaleString() }}</strong></div>
        <div class="stat-card"><span>音频时长</span><strong>{{ (usbStore.captureStatus.audio_packets_sent * 10 / 1000).toFixed(1) }} s</strong></div>
        <div class="stat-card"><span>采样格式</span><strong>48k 2ch</strong></div>
      </div>
      <div v-if="usbStore.captureStatus.last_error" class="error-box">
        ⚠ {{ usbStore.captureStatus.last_error }}
      </div>
      <details class="advanced" style="margin-top: var(--spacing-md);">
        <summary>更多操作（重同步 / 断开连接）</summary>
        <div style="display: flex; gap: var(--spacing-md); margin-top: var(--spacing-md);">
          <button class="btn btn-secondary" @click="usbStore.resync()">重同步 (Resync)</button>
          <button class="btn btn-danger" @click="stopSession">断开连接</button>
        </div>
      </details>
    </div>
  </div>
</template>

<script setup lang="ts">
import { computed, onMounted, reactive, ref } from "vue";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { useUsbStore } from "../stores/usb";
import type { CaptureSource, AudioSource } from "../stores/usb";

const usbStore = useUsbStore();
const scanning = ref(false);
const selectedDeviceId = ref<number | null>(null);

const sourceTabs: { value: CaptureSource; label: string }[] = [
  { value: "desktop", label: "屏幕" },
  { value: "camera", label: "摄像头 / 采集卡" },
  { value: "file", label: "本地视频" },
  { value: "rtsp", label: "RTSP 流" },
];

const config = reactive({
  // 默认「本地视频 + 跟随画面」——最常用组合，打开就能直接点开始
  source: "file" as CaptureSource,
  device: "",
  resolution: "720x1280",
  fps: 30,
  bitrate: 6000,
  audioSource: "follow" as AudioSource,
  audioDevice: "",
});

/** 状态横幅：一句话说清「现在在推什么 / 还差哪一步」 */
const runState = computed(() => {
  const cap = usbStore.captureStatus;
  if (cap.active) {
    const name = config.source === "file"
      ? (config.device ? config.device.split(/[\\/]/).pop() : "本地视频")
      : (sourceLabel.value || "画面");
    const sound = config.audioSource === "off"
      ? "声音：手机麦克风"
      : "声音：素材音轨";
    return {
      cls: "run-on",
      title: "正在推流到手机",
      detail: `${name} · ${config.resolution.replace("x", "×")} · ${config.fps}fps · ${sound} · 已推 ${cap.frames_sent.toLocaleString()} 帧`,
    };
  }
  if (usbStore.status.active) {
    return {
      cls: "run-ready",
      title: "手机已连接，还没开始推流",
      detail: "选好画面来源，点下面的「开始推流」",
    };
  }
  return {
    cls: "run-idle",
    title: "手机未连接",
    detail: "插数据线 → 点「刷新设备」→ 点设备行的「连接」",
  };
});

const sourceLabel = computed(() => {
  const tab = sourceTabs.find(s => s.value === usbStore.captureStatus.source);
  return tab?.label || usbStore.captureStatus.source || "-";
});

async function pickVideoFile() {
  try {
    const picked = await openFileDialog({
      title: "选择要推流的本地视频",
      multiple: false,
      filters: [{
        name: "视频文件",
        extensions: ["mp4", "mov", "mkv", "webm", "avi", "flv", "ts"],
      }],
    });
    if (typeof picked === "string" && picked) {
      config.device = picked;
    }
  } catch (e) {
    console.error("选择文件失败", e);
  }
}

const audioSourceLabel = computed(() => {
  const map: Record<string, string> = { off: "关闭", mic: "麦克风", follow: "跟随画面" };
  return map[usbStore.captureStatus.audio_source] || usbStore.captureStatus.audio_source || "-";
});

const canStart = computed(() => {
  if (config.source !== "desktop" && !config.device.trim()) return false;
  // mic 模式必须选设备；follow + desktop/camera 需要设备否则后端会静默跳过音频
  if (config.audioSource === "mic" && !config.audioDevice.trim()) return false;
  return true;
});

async function loadDevices() {
  scanning.value = true;
  try {
    await usbStore.listDevices();
  } catch (e: any) {
    alert(`扫描失败: ${e.message || e}`);
  } finally {
    scanning.value = false;
  }
}

async function loadCaptureDevices() {
  try {
    await usbStore.listCaptureDevices();
  } catch (e: any) {
    alert(`枚举摄像头失败: ${e.message || e}`);
  }
}

async function startSession(deviceId: number) {
  const [w, h] = config.resolution.split("x").map(Number);
  try {
    await usbStore.start(deviceId, w, h, config.fps, config.bitrate);
  } catch (e: any) {
    alert(`连接失败: ${e.message || e}`);
  }
}

async function stopSession() {
  await usbStore.stop();
  selectedDeviceId.value = null;
}

async function startCapture() {
  const [w, h] = config.resolution.split("x").map(Number);
  try {
    await usbStore.captureStart({
      source: config.source,
      device: config.device.trim(),
      width: w,
      height: h,
      fps: config.fps,
      bitrate_kbps: config.bitrate,
      audio_source: config.audioSource,
      audio_device: config.audioDevice.trim(),
    });
  } catch (e: any) {
    alert(`推流启动失败: ${e.message || e}`);
  }
}

onMounted(() => {
  loadDevices();
  loadCaptureDevices();
  usbStore.refresh();
});
</script>

<style scoped>
.page { max-width: 1000px; }

/* ---------- 顶部状态横幅 ---------- */
.run-banner {
  display: flex; align-items: center; gap: 14px;
  padding: 14px 18px; margin-bottom: var(--spacing-lg);
  border-radius: var(--radius-md);
  border: 1px solid var(--color-border);
  background: var(--color-surface-2);
}
.run-banner .run-dot {
  width: 12px; height: 12px; border-radius: 50%; flex: 0 0 12px;
  background: var(--color-text-dimmer);
}
.run-banner .run-text { flex: 1; display: flex; flex-direction: column; gap: 3px; min-width: 0; }
.run-banner .run-text strong { font-size: var(--font-size-md); }
.run-banner .run-text span {
  font-size: var(--font-size-sm); color: var(--color-text-dim);
  overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
}
.run-banner.run-on {
  border-color: rgba(40, 167, 69, 0.45);
  background: rgba(40, 167, 69, 0.10);
}
.run-banner.run-on .run-dot {
  background: #2ea043;
  box-shadow: 0 0 0 0 rgba(46, 160, 67, 0.6);
  animation: runPulse 1.6s ease-out infinite;
}
.run-banner.run-on .run-text strong { color: #2ea043; }
.run-banner.run-ready { border-color: rgba(59, 130, 246, 0.45); background: rgba(59, 130, 246, 0.10); }
.run-banner.run-ready .run-dot { background: #3b82f6; }
.run-banner.run-ready .run-text strong { color: #3b82f6; }
@keyframes runPulse {
  0%   { box-shadow: 0 0 0 0 rgba(46, 160, 67, 0.55); }
  70%  { box-shadow: 0 0 0 9px rgba(46, 160, 67, 0); }
  100% { box-shadow: 0 0 0 0 rgba(46, 160, 67, 0); }
}

/* ---------- 折叠的高级区 ---------- */
.advanced {
  margin-top: var(--spacing-lg);
  border: 1px solid var(--color-border);
  border-radius: var(--radius-md);
  background: var(--color-surface-2);
  padding: 10px 14px;
}
.advanced > summary {
  cursor: pointer; font-size: var(--font-size-sm);
  color: var(--color-text-dim); user-select: none;
  list-style: none;
}
.advanced > summary::-webkit-details-marker { display: none; }
.advanced > summary::before { content: "▸ "; }
.advanced[open] > summary::before { content: "▾ "; }
.advanced[open] > summary { margin-bottom: 4px; }

.btn-lg { padding: 13px 30px; font-size: var(--font-size-md); font-weight: 600; }

.section h1 { font-size: var(--font-size-2xl); margin: 0 0 4px 0; }
.subtitle { color: var(--color-text-dim); margin: 0 0 var(--spacing-lg) 0; }
.hint { color: var(--color-text-dim); font-size: var(--font-size-sm); line-height: 1.6; }
.hint.warn { color: #e5a50a; }
.empty {
  padding: var(--spacing-xl);
  text-align: center;
  color: var(--color-text-dim);
  background: var(--color-surface-2);
  border-radius: var(--radius-md);
  border: 1px dashed var(--color-border);
  line-height: 1.8;
}
.device-list { display: flex; flex-direction: column; gap: var(--spacing-md); }
.device-row {
  display: flex; align-items: center; gap: var(--spacing-md);
  padding: var(--spacing-md);
  background: var(--color-surface-2);
  border: 1px solid var(--color-border);
  border-radius: var(--radius-md);
  cursor: pointer;
  transition: all 0.15s;
}
.device-row:hover { border-color: var(--color-primary); }
.device-row.selected { border-color: var(--color-primary); box-shadow: 0 0 0 2px var(--color-primary-glow); }
.device-icon { font-size: 32px; }
.device-info { flex: 1; }
.device-serial { font-family: ui-monospace, monospace; font-size: var(--font-size-sm); font-weight: 600; }
.device-meta { font-size: var(--font-size-xs); color: var(--color-text-dim); }
.handshake-ok {
  margin-top: var(--spacing-md); padding: 10px 14px;
  background: rgba(40, 167, 69, 0.1); border: 1px solid rgba(40, 167, 69, 0.3);
  border-radius: var(--radius-md); color: #2ea043; font-size: var(--font-size-sm);
}
.source-tabs { display: flex; gap: 8px; margin: var(--spacing-md) 0; flex-wrap: wrap; }
.source-tab {
  padding: 8px 16px; border: 1px solid var(--color-border); border-radius: var(--radius-md);
  background: var(--color-surface-2); color: var(--color-text-dim); cursor: pointer; font-size: var(--font-size-sm);
}
.source-tab.active { border-color: var(--color-primary); color: var(--color-primary); background: var(--color-primary-glow); }
.source-tab:disabled { opacity: 0.5; cursor: not-allowed; }
.source-config { padding: var(--spacing-md); background: var(--color-surface-2); border-radius: var(--radius-md); }
.audio-section { padding: var(--spacing-md); background: var(--color-surface-2); border-radius: var(--radius-md); border: 1px solid var(--color-border); }
.audio-title { font-size: var(--font-size-sm); font-weight: 600; margin-bottom: var(--spacing-md); }
.audio-row { display: flex; gap: var(--spacing-md); align-items: flex-end; flex-wrap: wrap; }
.audio-label { display: flex; flex-direction: column; gap: 6px; font-size: var(--font-size-sm); color: var(--color-text-dim); min-width: 160px; }
.audio-label select {
  padding: 8px 12px; background: var(--color-surface); border: 1px solid var(--color-border);
  border-radius: var(--radius-md); color: var(--color-text); font-size: var(--font-size-sm);
}
.wide-select, .wide-input {
  width: 100%; max-width: 520px; padding: 9px 12px;
  background: var(--color-surface); border: 1px solid var(--color-border);
  border-radius: var(--radius-md); color: var(--color-text); font-size: var(--font-size-sm);
}
.config-grid { display: grid; grid-template-columns: 1fr 1fr 1fr; gap: var(--spacing-md); }
.config-grid label { display: flex; flex-direction: column; gap: 6px; font-size: var(--font-size-sm); color: var(--color-text-dim); }
.config-grid select, .config-grid input {
  padding: 8px 12px; background: var(--color-surface-2); border: 1px solid var(--color-border);
  border-radius: var(--radius-md); color: var(--color-text); font-size: var(--font-size-sm);
}
.stat-grid { display: grid; grid-template-columns: repeat(4, 1fr); gap: var(--spacing-md); }
.stat-card {
  display: flex; flex-direction: column; gap: 6px; padding: var(--spacing-md);
  background: var(--color-surface-2); border-radius: var(--radius-md); border: 1px solid var(--color-border);
}
.stat-card span { font-size: var(--font-size-xs); color: var(--color-text-dim); }
.stat-card strong { font-size: var(--font-size-lg); font-family: ui-monospace, monospace; }
.error-box {
  margin-top: var(--spacing-md); padding: 10px 14px;
  background: rgba(229, 57, 53, 0.1); border: 1px solid rgba(229, 57, 53, 0.3);
  border-radius: var(--radius-md); color: #ff6b6b; font-size: var(--font-size-sm);
}
</style>
