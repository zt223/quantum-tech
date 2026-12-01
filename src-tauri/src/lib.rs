// Quantum Tech - Rust Core
// 1:1 reimplementation of Sihai's core native modules

pub mod commands;
pub mod config;
pub mod dedup;
pub mod error;
pub mod external;
pub mod ffmpeg;
pub mod usbmux;
pub mod usb_direct;
pub mod mediamtx;
pub mod whisper;
pub mod auth;

use tauri::Manager;

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .manage(commands::AppState::default())
        .invoke_handler(tauri::generate_handler![
            // External binary management
            commands::external_get_paths,
            commands::external_health_check,

            // FFmpeg / Streaming
            commands::ffmpeg_start_rtsp,
            commands::ffmpeg_write_rtsp_chunk,
            commands::ffmpeg_stop_rtsp,
            commands::ffmpeg_rtsp_status,

            // MediaMTX gateway
            commands::mediamtx_start,
            commands::mediamtx_stop,
            commands::mediamtx_status,
            commands::mediamtx_generate_config,

            // USB Direct (iPhone VCam injection)
            commands::usb_list_devices,
            commands::usb_direct_start,
            commands::usb_direct_write,
            commands::usb_direct_stop,
            commands::usb_direct_status,
            commands::usb_direct_resync,

            // Whisper ASR
            commands::whisper_transcribe_file,
            commands::whisper_version,

            // Dedup (抖音无人直播反重复检测)
            commands::dedup_get_config,
            commands::dedup_set_config,
            commands::dedup_randomize,
            commands::dedup_generate_filters,

            // Auth / Machine
            commands::auth_machine_hash,
            commands::auth_system_profile,

            // Generic
            commands::open_path_in_folder,
        ])
        .setup(|app| {
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("error while running quantum-tech application");
}
