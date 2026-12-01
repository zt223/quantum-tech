import { defineStore } from "pinia";
import { invoke } from "@tauri-apps/api/core";

export interface FfmpegStatus {
  active: boolean;
  target: string;
  frame_rate: number;
  last_error?: string;
}

export interface FfmpegStartParams {
  target_url: string;
  protocol: "rtsp" | "rtmp";
  frame_rate: number;
  video_crf?: number;
  video_bitrate_kbps?: number;
  maxrate_kbps?: number;
  bufsize_kbps?: number;
  width: number;
  height: number;
}

export const useFfmpegStore = defineStore("ffmpeg", {
  state: () => ({
    status: { active: false } as FfmpegStatus,
  }),

  actions: {
    async start(params: FfmpegStartParams) {
      await invoke("ffmpeg_start_rtsp", { params });
      await this.refresh();
    },

    async writeChunk(data: Uint8Array) {
      await invoke("ffmpeg_write_rtsp_chunk", { data: Array.from(data) });
    },

    async stop() {
      await invoke("ffmpeg_stop_rtsp");
      await this.refresh();
    },

    async refresh() {
      this.status = await invoke<FfmpegStatus>("ffmpeg_rtsp_status");
    },
  },
});
