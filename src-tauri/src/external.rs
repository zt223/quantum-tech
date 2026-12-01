use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;
use tauri::AppHandle;

use crate::config::{ffmpeg_path, ffprobe_path, mediamtx_path, whisper_path, whisper_model_path};
use crate::error::{QuantumError, QuantumResult};

/// Tracks all external binary processes managed by the app
pub struct ExternalProcesses {
    pub ffmpeg: Mutex<Option<Child>>,
    pub mediamtx: Mutex<Option<Child>>,
    pub whisper: Mutex<Option<Child>>,
}

impl Default for ExternalProcesses {
    fn default() -> Self {
        Self {
            ffmpeg: Mutex::new(None),
            mediamtx: Mutex::new(None),
            whisper: Mutex::new(None),
        }
    }
}

/// Resolved paths to all bundled binaries
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExternalPaths {
    pub ffmpeg: PathBuf,
    pub ffprobe: PathBuf,
    pub mediamtx: PathBuf,
    pub whisper: PathBuf,
    pub whisper_model: PathBuf,
}

impl ExternalPaths {
    pub fn resolve(app: &AppHandle) -> Self {
        Self {
            ffmpeg: ffmpeg_path(app),
            ffprobe: ffprobe_path(app),
            mediamtx: mediamtx_path(app),
            whisper: whisper_path(app),
            whisper_model: whisper_model_path(app),
        }
    }
}

/// Health check result for one binary
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BinaryHealth {
    pub name: String,
    pub path: PathBuf,
    pub exists: bool,
    pub version: Option<String>,
}

impl ExternalPaths {
    pub fn health_check(&self) -> Vec<BinaryHealth> {
        let mut results = Vec::new();

        for (name, path, args) in [
            ("ffmpeg", &self.ffmpeg, vec!["-version".to_string()]),
            ("ffprobe", &self.ffprobe, vec!["-version".to_string()]),
            ("mediamtx", &self.mediamtx, vec!["--help".to_string()]),
            ("whisper-cli", &self.whisper, vec!["--help".to_string()]),
        ] {
            let exists = path.exists();
            let version = if exists {
                Command::new(path)
                    .args(&args)
                    .stdout(Stdio::piped())
                    .stderr(Stdio::piped())
                    .output()
                    .ok()
                    .and_then(|o| {
                        String::from_utf8_lossy(if o.stdout.is_empty() { &o.stderr } else { &o.stdout })
                            .lines()
                            .next()
                            .map(|s| s.trim().to_string())
                    })
            } else {
                None
            };
            results.push(BinaryHealth {
                name: name.to_string(),
                path: path.clone(),
                exists,
                version,
            });
        }

        results
    }
}

/// Spawn an external process with inherited env
pub fn spawn_command(cmd: &str, args: &[&str], cwd: Option<&PathBuf>) -> QuantumResult<Child> {
    let mut command = Command::new(cmd);
    command
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    if let Some(cwd) = cwd {
        command.current_dir(cwd);
    }

    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        // CREATE_NO_WINDOW = 0x08000000
        command.creation_flags(0x08000000);
    }

    command.spawn().map_err(|e| QuantumError::SpawnFailed(format!("{} {:?}: {}", cmd, args, e)))
}
