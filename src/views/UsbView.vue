<template>
  <div class="page">
    <section class="section">
      <h1>USB VCam 注入</h1>
      <p class="subtitle">连接 iPhone 上的 VCam App，通过数据线把合成画面注入手机</p>
    </section>

    <div class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">设备发现</h3>
      <div style="display: flex; gap: var(--spacing-md); margin-bottom: var(--spacing-md);">
        <button class="btn btn-primary" @click="loadDevices" :disabled="scanning">
          {{ scanning ? "扫描中..." : "刷新设备" }}
        </button>
      </div>

      <div v-if="usbStore.devices.length === 0" class="empty">
        未检测到 USB 设备。请确认：<br>
        1. iPhone 通过数据线连接电脑<br>
        2. iPhone 上已安装 VCam App（bundle: com.hujao.ai 或兼容应用）<br>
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
            class="btn btn-danger" @click="stopSession"
          >停止</button>
          <button
            v-else class="btn btn-primary" @click="startSession(d.device_id)"
            :disabled="usbStore.status.active"
          >连接</button>
        </div>
      </div>
    </div>

    <div v-if="usbStore.status.active" class="card" style="margin-bottom: var(--spacing-lg);">
      <h3 class="card-title">会话状态</h3>
      <div class="stat-grid">
        <div class="stat-card"><span>Frame Generation</span><strong>{{ usbStore.status.generation }}</strong></div>
        <div class="stat-card"><span>Sequence</span><strong>{{ usbStore.status.last_sequence }}</strong></div>
        <div class="stat-card"><span>已发送帧数</span><strong>{{ usbStore.status.frames_sent.toLocaleString() }}</strong></div>
        <div class="stat-card"><span>已发送字节</span><strong>{{ (usbStore.status.bytes_sent / 1024 / 1024).toFixed(1) }} MB</strong></div>
      </div>
      <div style="display: flex; gap: var(--spacing-md); margin-top: var(--spacing-md);">
        <button class="btn btn-secondary" @click="usbStore.resync()">重同步 (Resync)</button>
        <button class="btn btn-danger" @click="stopSession">断开连接</button>
      </div>
    </div>

    <div class="card">
      <h3 class="card-title">编码配置</h3>
      <div class="config-grid">
        <label>分辨率
          <select v-model="config.resolution">
            <option value="1080x1920">1080×1920 (竖屏)</option>
            <option value="720x1280">720×1280 (竖屏)</option>
            <option value="1920x1080">1920×1080 (横屏)</option>
          </select>
        </label>
        <label>帧率
          <select v-model.number="config.fps">
            <option :value="30">30 fps</option>
            <option :value="24">24 fps</option>
            <option :value="60">60 fps</option>
          </select>
        </label>
        <label>码率上限 (kbps)
          <input type="number" v-model.number="config.bitrate" min="1000" step="500" />
        </label>
      </div>
    </div>
  </div>
</template>

<script setup lang="ts">
import { onMounted, ref, reactive } from "vue";
import { useUsbStore } from "../stores/usb";

const usbStore = useUsbStore();
const scanning = ref(false);
const selectedDeviceId = ref<number | null>(null);

const config = reactive({
  resolution: "1080x1920",
  fps: 30,
  bitrate: 6000,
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

async function startSession(deviceId: number) {
  const [w, h] = config.resolution.split("x").map(Number);
  try {
    await usbStore.start(deviceId, w, h, config.fps, config.bitrate);
  } catch (e: any) {
    alert(`启动失败: ${e.message || e}`);
  }
}

async function stopSession() {
  await usbStore.stop();
  selectedDeviceId.value = null;
}

onMounted(loadDevices);
</script>

<style scoped>
.page { max-width: 1000px; }
.section h1 { font-size: var(--font-size-2xl); margin: 0 0 4px 0; }
.subtitle { color: var(--color-text-dim); margin: 0 0 var(--spacing-lg) 0; }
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
.config-grid { display: grid; grid-template-columns: 1fr 1fr 1fr; gap: var(--spacing-md); }
.config-grid label { display: flex; flex-direction: column; gap: 6px; font-size: var(--font-size-sm); color: var(--color-text-dim); }
.config-grid select, .config-grid input {
  padding: 8px 12px; background: var(--color-surface-2); border: 1px solid var(--color-border);
  border-radius: var(--radius-md); color: var(--color-text); font-size: var(--font-size-sm);
}
</style>
