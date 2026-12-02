use std::path::{Path, PathBuf};
use tauri::{AppHandle, Manager};
use serde::{Deserialize, Serialize};

/// Magic header for USB Direct frames (四海 uses "HJUD")
pub const USB_DIRECT_MAGIC: &[u8; 4] = b"HJUD";

/// Default USB Direct port on iPhone (via usbmux tunnel)
pub const USB_DIRECT_PORT: u16 = 38471;

/// usbmuxd port on local machine
pub const USBMUX_PORT: u16 = 27015;

/// USB Direct engine version
pub const USB_DIRECT_ENGINE: &str = "stable-webcodecs-annexb-pcm-v1";
pub const USB_DIRECT_FALLBACK_ENGINE: &str = "stable-timestamped-mpegts-v1";

/// Audio packet size: 10ms / 48kHz / 2ch / s16le
pub const USB_DIRECT_AUDIO_PACKET_BYTES: usize = 1920;

/// MPEG-TS packet size
pub const MPEGTS_PACKET_SIZE: usize = 188;
pub const MPEGTS_SYNC_BYTE: u8 = 0x47;

/// Default video profile (竖屏 1080p30@6Mbps → 720p30@4Mbps → 720p24@3Mbps)
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VideoProfile {
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub bitrate_kbps: u32,
    /// true=竖屏  false=横屏 —— 对标 usb-direct-profiles.js
    pub portrait: bool,
    pub name: String,
}

impl VideoProfile {
    /// 对齐四海 getProfileList()
    pub fn all() -> Vec<VideoProfile> {
        vec![
            VideoProfile { width: 1080, height: 1920, fps: 30, bitrate_kbps: 6000, portrait: true,  name: "1080p30".into() },
            VideoProfile { width: 720,  height: 1280, fps: 30, bitrate_kbps: 4500, portrait: true,  name: "720p30".into()  },
            VideoProfile { width: 720,  height: 1280, fps: 24, bitrate_kbps: 3000, portrait: true,  name: "720p24".into()  },
            VideoProfile { width: 1920, height: 1080, fps: 30, bitrate_kbps: 6000, portrait: false, name: "1080p30-landscape".into() },
            VideoProfile { width: 1280, height: 720,  fps: 30, bitrate_kbps: 4500, portrait: false, name: "720p30-landscape".into()  },
            VideoProfile { width: 1280, height: 720,  fps: 24, bitrate_kbps: 3000, portrait: false, name: "720p24-landscape".into()  },
        ]
    }

    /// 对齐四海 getBitratePresets()
    pub fn bitrate_presets() -> Vec<u32> {
        vec![0, 4500, 8000, 12000]  // 0=自动
    }

    /// 按名字找
    pub fn find(name: &str) -> Option<VideoProfile> {
        Self::all().into_iter().find(|p| p.name == name)
    }
}

impl Default for VideoProfile {
    fn default() -> Self {
        VideoProfile {
            width: 1080,
            height: 1920,
            fps: 30,
            bitrate_kbps: 6000,
            portrait: true,
            name: "1080p30".into(),
        }
    }
}

/// Mediamtx default ports (MediaMTX v1.18 defaults)
pub const DEFAULT_RTSP_PORT: u16 = 8554;
pub const DEFAULT_RTMP_PORT: u16 = 1935;
pub const DEFAULT_HLS_PORT: u16 = 8888;
pub const DEFAULT_WEBRTC_PORT: u16 = 8889;

/// LAN streaming defaults
pub const LAN_STREAMING_CONTROL_PORT: u16 = 9002;
pub const LAN_STREAMING_DISCOVERY_PORT: u16 = 9001;

/// Auth server (四海 用 api.hujao.xin)
pub const AUTH_SERVER_ORIGIN: &str = "https://api.hujao.xin";
pub const AUTH_REQUEST_TIMEOUT_MS: u64 = 10000;

/// Douyin Buyin API
pub const DOUYIN_BUYIN_ORIGIN: &str = "https://buyin.jinritemai.com";

/// Application resource path resolver
pub fn resource_path(app: &AppHandle, relative: &str) -> PathBuf {
    app.path()
        .resolve(relative, tauri::path::BaseDirectory::Resource)
        .unwrap_or_else(|_| PathBuf::from(relative))
}

/// Get bundled ffmpeg path
pub fn ffmpeg_path(app: &AppHandle) -> PathBuf {
    let p = resource_path(app, "resources/ffmpeg/ffmpeg.exe");
    if p.exists() { p } else { PathBuf::from("ffmpeg") }
}

pub fn ffprobe_path(app: &AppHandle) -> PathBuf {
    let p = resource_path(app, "resources/ffmpeg/ffprobe.exe");
    if p.exists() { p } else { PathBuf::from("ffprobe") }
}

pub fn mediamtx_path(app: &AppHandle) -> PathBuf {
    let p = resource_path(app, "resources/mediamtx/mediamtx.exe");
    if p.exists() { p } else { PathBuf::from("mediamtx") }
}

pub fn whisper_path(app: &AppHandle) -> PathBuf {
    let p = resource_path(app, "resources/whisper/whisper-cli.exe");
    if p.exists() { p } else { PathBuf::from("whisper-cli") }
}

pub fn whisper_model_path(app: &AppHandle) -> PathBuf {
    resource_path(app, "resources/whisper/models/ggml-base.bin")
}

/// User data directory for runtime configs
pub fn user_data_dir(app: &AppHandle) -> PathBuf {
    app.path()
        .app_data_dir()
        .unwrap_or_else(|_| PathBuf::from("./data"))
}

pub fn runtime_dir(app: &AppHandle) -> PathBuf {
    let d = user_data_dir(app).join("runtime");
    let _ = std::fs::create_dir_all(&d);
    d
}

#[allow(dead_code)]
pub fn ensure_dir(path: &Path) -> std::io::Result<()> {
    if !path.exists() {
        std::fs::create_dir_all(path)?;
    }
    Ok(())
}
