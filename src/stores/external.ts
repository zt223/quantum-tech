import { defineStore } from "pinia";
import { invoke } from "@tauri-apps/api/core";

export interface BinaryHealth {
  name: string;
  path: string;
  exists: boolean;
  version?: string;
}

export interface ExternalPaths {
  ffmpeg: string;
  ffprobe: string;
  mediamtx: string;
  whisper: string;
  whisper_model: string;
}

export const useExternalStore = defineStore("external", {
  state: () => ({
    paths: null as ExternalPaths | null,
    health: [] as BinaryHealth[],
    loading: false,
  }),

  actions: {
    async load() {
      this.loading = true;
      try {
        this.paths = await invoke<ExternalPaths>("external_get_paths");
        this.health = await invoke<BinaryHealth[]>("external_health_check");
      } finally {
        this.loading = false;
      }
    },

    status(name: string) {
      return this.health.find(h => h.name === name);
    },
  },
});
