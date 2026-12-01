use thiserror::Error;
use std::io;

#[derive(Error, Debug)]
pub enum QuantumError {
    #[error("IO error: {0}")]
    Io(#[from] io::Error),

    #[error("JSON error: {0}")]
    Json(#[from] serde_json::Error),

    #[error("External binary not found: {0}")]
    BinaryNotFound(String),

    #[error("Process spawn failed: {0}")]
    SpawnFailed(String),

    #[error("Process exited with code {code}: {stderr}")]
    ProcessExited { code: i32, stderr: String },

    #[error("FFmpeg error: {0}")]
    FfmpegError(String),

    #[error("USB error: {0}")]
    UsbError(String),

    #[error("USB mux error: {0}")]
    UsbMuxError(String),

    #[error("USB Direct session not active")]
    UsbDirectInactive,

    #[error("USB Direct handshake failed: {0}")]
    UsbHandshakeFailed(String),

    #[error("MPEGTS error: {0}")]
    MpegTsError(String),

    #[error("Configuration error: {0}")]
    ConfigError(String),

    #[error("Auth error: {0}")]
    AuthError(String),

    #[error("Tauri error: {0}")]
    Tauri(#[from] tauri::Error),

    #[error("Timeout: {0}")]
    Timeout(String),

    #[error("Not implemented: {0}")]
    NotImplemented(String),

    #[error("{0}")]
    Other(String),
}

pub type QuantumResult<T> = Result<T, QuantumError>;

// Tauri 2 uses String for IPC error conversion - our errors implement Display
// which is automatically handled by Tauri's IpcResponse trait
