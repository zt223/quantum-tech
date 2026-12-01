//! Tauri IPC command handlers - the bridge between Vue 3 frontend and Rust backend.

use serde::{Deserialize, Serialize};
use std::sync::Mutex;
use tauri::{AppHandle, Manager, State};

use crate::auth::{machine_hash, system_profile};
use crate::config::{ffmpeg_path, mediamtx_path, whisper_model_path, whisper_path};
use crate::dedup::DedupConfig;
use crate::external::{BinaryHealth, ExternalPaths};
use crate::ffmpeg::{FfmpegSession, FfmpegStartParams, FfmpegStatus};
use crate::mediamtx::{MediamtxConfig, MediamtxManager, MediamtxStatus};
use crate::usbmux::list_devices;
use crate::usb_direct::Session as UsbDirectSession;
use crate::whisper::{WhisperConfig, WhisperResult, WhisperRunner};

/// Shared application state (managed via Tauri state)
pub struct AppState {
    pub ffmpeg: Mutex<FfmpegSession>,
    pub usb_direct: Mutex<UsbDirectSession>,
    pub mediamtx: Mutex<Option<MediamtxManager>>,
    pub dedup: Mutex<DedupConfig>,
}

impl Default for AppState {
    fn default() -> Self {
        Self {
            ffmpeg: Mutex::new(FfmpegSession::new()),
            usb_direct: Mutex::new(UsbDirectSession::new()),
            mediamtx: Mutex::new(None),
            dedup: Mutex::new(DedupConfig::default()),
        }
    }
}

// ============ External binary management ============

#[tauri::command]
pub fn external_get_paths(app: AppHandle) -> ExternalPaths {
    ExternalPaths::resolve(&app)
}

#[tauri::command]
pub fn external_health_check(app: AppHandle) -> Vec<BinaryHealth> {
    ExternalPaths::resolve(&app).health_check()
}

// ============ FFmpeg / RTSP Streaming ============

#[tauri::command]
pub async fn ffmpeg_start_rtsp(
    app: AppHandle,
    state: State<'_, AppState>,
    params: FfmpegStartParams,
) -> Result<(), String> {
    let ffmpeg = ffmpeg_path(&app);
    let session = state.ffmpeg.lock().unwrap();
    session.start(&ffmpeg, params).map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn ffmpeg_write_rtsp_chunk(
    state: State<'_, AppState>,
    data: Vec<u8>,
) -> Result<(), String> {
    let session = state.ffmpeg.lock().unwrap();
    session.write_chunk(data).map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn ffmpeg_stop_rtsp(state: State<'_, AppState>) -> Result<(), String> {
    let session = state.ffmpeg.lock().unwrap();
    session.stop();
    Ok(())
}

#[tauri::command]
pub fn ffmpeg_rtsp_status(state: State<'_, AppState>) -> FfmpegStatus {
    state.ffmpeg.lock().unwrap().status()
}

// ============ MediaMTX ============

#[tauri::command]
pub fn mediamtx_start(
    app: AppHandle,
    state: State<'_, AppState>,
    config: MediamtxConfig,
) -> Result<(), String> {
    let exe = mediamtx_path(&app);
    let data_dir = app.path().app_data_dir()
        .unwrap_or_else(|_| std::path::PathBuf::from("./data"))
        .join("runtime");
    let _ = std::fs::create_dir_all(&data_dir);

    let manager = MediamtxManager::new(exe);
    manager.start(config, &data_dir).map_err(|e| e.to_string())?;

    let mut guard = state.mediamtx.lock().unwrap();
    *guard = Some(manager);
    Ok(())
}

#[tauri::command]
pub fn mediamtx_stop(state: State<'_, AppState>) -> Result<(), String> {
    let mut guard = state.mediamtx.lock().unwrap();
    if let Some(ref mgr) = *guard {
        mgr.stop();
    }
    Ok(())
}

#[tauri::command]
pub fn mediamtx_status(state: State<'_, AppState>) -> MediamtxStatus {
    let guard = state.mediamtx.lock().unwrap();
    guard.as_ref().map(|m| m.status()).unwrap_or_default()
}

#[tauri::command]
pub fn mediamtx_generate_config(cfg: MediamtxConfig) -> String {
    cfg.to_yml()
}

// ============ USB Direct ============

#[tauri::command]
pub fn usb_list_devices() -> Result<Vec<serde_json::Value>, String> {
    let devices = list_devices(4000).map_err(|e| e.to_string())?;
    let json = devices.iter().map(|d| {
        serde_json::json!({
            "device_id": d.device_id,
            "serial": d.serial_number,
            "product_id": d.product_id,
            "vendor_id": d.vendor_id,
            "connection_type": d.connection_type,
        })
    }).collect();
    Ok(json)
}

#[tauri::command]
pub fn usb_direct_start(
    state: State<'_, AppState>,
    device_id: u32,
    options: serde_json::Value,
) -> Result<(), String> {
    let session = state.usb_direct.lock().unwrap();
    // USB Direct 会话只需要 device_id；options 里的 width/height/fps 在 PC 端 FFmpeg 侧用
    let _ = options; // 前端传的配置，Rust 侧会话本身不需要
    session.start(device_id).map_err(|e| e.to_string())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UsbDirectWriteEnvelope {
    pub frame_type: u8,    // 16=Video, 17=Audio (HJUD v1)
    pub is_keyframe: bool,
    pub pts_us: u64,
    pub payload: Vec<u8>,
}

#[tauri::command]
pub fn usb_direct_write(
    state: State<'_, AppState>,
    envelope: UsbDirectWriteEnvelope,
) -> Result<(), String> {
    let frame_type = crate::usb_direct::FrameType::from_u8(envelope.frame_type)
        .ok_or_else(|| format!("unknown HJUD frame type: {}", envelope.frame_type))?;
    let session = state.usb_direct.lock().unwrap();
    match frame_type {
        crate::usb_direct::FrameType::Video => {
            session.write_video(&envelope.payload, envelope.is_keyframe, envelope.pts_us)
                .map_err(|e| e.to_string())
        }
        crate::usb_direct::FrameType::Audio => {
            session.write_audio(&envelope.payload, envelope.pts_us)
                .map_err(|e| e.to_string())
        }
        _ => Err(format!("unsupported frame type for direct write: {:?}", frame_type)),
    }
}

#[tauri::command]
pub fn usb_direct_stop(state: State<'_, AppState>) -> Result<(), String> {
    state.usb_direct.lock().unwrap().stop();
    Ok(())
}

#[tauri::command]
pub fn usb_direct_status(state: State<'_, AppState>) -> crate::usb_direct::SessionStats {
    state.usb_direct.lock().unwrap().stats()
}

#[tauri::command]
pub fn usb_direct_resync(_state: State<'_, AppState>) -> Result<(), String> {
    // 新版协议里 resync 通过 generation 递增处理，前端直接重连即可
    Ok(())
}

// ============ 去重 Dedup ============

#[tauri::command]
pub fn dedup_get_config(state: State<'_, AppState>) -> DedupConfig {
    state.dedup.lock().unwrap().clone()
}

#[tauri::command]
pub fn dedup_set_config(state: State<'_, AppState>, cfg: DedupConfig) -> Result<(), String> {
    *state.dedup.lock().unwrap() = cfg;
    Ok(())
}

#[tauri::command]
pub fn dedup_randomize(state: State<'_, AppState>) -> DedupConfig {
    let mut cfg = state.dedup.lock().unwrap();
    cfg.randomize();
    cfg.clone()
}

#[tauri::command]
pub fn dedup_generate_filters(state: State<'_, AppState>) -> (String, String) {
    let cfg = state.dedup.lock().unwrap();
    (cfg.video_filter(), cfg.audio_filter())
}

// ============ Whisper ============

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WhisperTranscribeRequest {
    pub input_path: String,
    pub language: Option<String>,
    pub threads: Option<u32>,
}

#[tauri::command]
pub fn whisper_transcribe_file(
    app: AppHandle,
    req: WhisperTranscribeRequest,
) -> Result<WhisperResult, String> {
    let runner = WhisperRunner::new(whisper_path(&app), whisper_model_path(&app));
    let mut cfg = WhisperConfig::default();
    if let Some(lang) = req.language { cfg.language = lang; }
    if let Some(t) = req.threads { cfg.threads = t; }
    runner.transcribe_file(&req.input_path, &cfg).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn whisper_version(app: AppHandle) -> String {
    let runner = WhisperRunner::new(whisper_path(&app), whisper_model_path(&app));
    runner.version().unwrap_or_else(|_| "whisper-cli (not found)".into())
}

// ============ Auth / Machine ============

#[tauri::command]
pub fn auth_machine_hash() -> Result<String, String> {
    machine_hash().map_err(|e| e.to_string())
}

#[tauri::command]
pub fn auth_system_profile() -> Result<crate::auth::SystemProfile, String> {
    system_profile().map_err(|e| e.to_string())
}

// ============ Generic ============

#[tauri::command]
pub fn open_path_in_folder(path: String) -> Result<(), String> {
    #[cfg(windows)]
    {
        std::process::Command::new("explorer").arg("/select,").arg(&path).spawn()
            .map_err(|e| e.to_string())?;
    }
    #[cfg(target_os = "macos")]
    {
        std::process::Command::new("open").arg("-R").arg(&path).spawn()
            .map_err(|e| e.to_string())?;
    }
    #[cfg(target_os = "linux")]
    {
        let dir = std::path::Path::new(&path).parent().unwrap_or(std::path::Path::new(&path));
        std::process::Command::new("xdg-open").arg(dir).spawn()
            .map_err(|e| e.to_string())?;
    }
    Ok(())
}
