import { defineStore } from "pinia";
import { invoke } from "@tauri-apps/api/core";

export interface MediamtxConfig {
  rtsp_port: number;
  rtmp_port: number;
  hls_port: number;
  webrtc_port: number;
  listen_addr: string;
  path_live_name: string;
  path_live_source: string;
}

export interface MediamtxStatus {
  active: boolean;
  config?: MediamtxConfig;
}

export const useMediamtxStore = defineStore("mediamtx", {
  state: () => ({
    status: { active: false } as MediamtxStatus,
    config: {
      rtsp_port: 554,
      rtmp_port: 1935,
      hls_port: 8888,
      webrtc_port: 8889,
      listen_addr: "0.0.0.0",
      path_live_name: "live",
      path_live_source: "publisher",
    } as MediamtxConfig,
  }),

  actions: {
    async start() {
      await invoke("mediamtx_start", { config: this.config });
      await this.refresh();
    },

    async stop() {
      await invoke("mediamtx_stop");
      await this.refresh();
    },

    async refresh() {
      this.status = await invoke<MediamtxStatus>("mediamtx_status");
    },

    generateYaml() {
      return invoke<string>("mediamtx_generate_config", { config: this.config });
    },
  },
});
