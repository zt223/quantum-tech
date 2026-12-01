import { defineStore } from "pinia";
import { invoke } from "@tauri-apps/api/core";

export interface UsbDevice {
  device_id: number;
  serial: string;
  product_id: number;
  vendor_id: number;
  connection_type: string;
}

export interface UsbDirectStatus {
  active: boolean;
  generation: number;
  last_sequence: number;
  frames_sent: number;
  bytes_sent: number;
  last_error?: string;
}

export const useUsbStore = defineStore("usb", {
  state: () => ({
    devices: [] as UsbDevice[],
    status: { active: false } as UsbDirectStatus,
    selectedDeviceId: null as number | null,
  }),

  actions: {
    async listDevices() {
      this.devices = await invoke<UsbDevice[]>("usb_list_devices");
    },

    async start(deviceId: number, width = 1080, height = 1920, fps = 30, bitrateKbps = 6000) {
      await invoke("usb_direct_start", {
        deviceId,
        options: { device_id: deviceId, width, height, fps, bitrate_kbps: bitrateKbps, audio_enabled: true },
      });
      this.selectedDeviceId = deviceId;
      await this.refresh();
    },

    async writeFrame(envelope: { frame_type: number; is_keyframe: boolean; pts_us: number; payload: Uint8Array }) {
      await invoke("usb_direct_write", {
        envelope: { ...envelope, payload: Array.from(envelope.payload) },
      });
    },

    async stop() {
      await invoke("usb_direct_stop");
      this.selectedDeviceId = null;
      await this.refresh();
    },

    async resync() {
      await invoke("usb_direct_resync");
    },

    async refresh() {
      this.status = await invoke<UsbDirectStatus>("usb_direct_status");
    },
  },
});
