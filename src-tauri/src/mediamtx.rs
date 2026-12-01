//! MediaMTX local gateway manager.
//! Generates configs, starts/stops the process.
//! Mirrors 四海 ensureLocalRtspServer + buildManagedMediaMtxConfig.

use serde::{Deserialize, Serialize};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};

use crate::config::{
    DEFAULT_HLS_PORT, DEFAULT_RTMP_PORT, DEFAULT_RTSP_PORT, DEFAULT_WEBRTC_PORT,
};
use crate::error::{QuantumError, QuantumResult};

/// Ports allocated to our managed mediamtx instance
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MediamtxConfig {
    pub rtsp_port: u16,
    pub rtmp_port: u16,
    pub hls_port: u16,
    pub webrtc_port: u16,
    pub api_port: u16,
    pub listen_addr: String,
    pub path_live_name: String,
    pub path_live_source: String,
}

impl Default for MediamtxConfig {
    fn default() -> Self {
        Self {
            rtsp_port: DEFAULT_RTSP_PORT,
            rtmp_port: DEFAULT_RTMP_PORT,
            hls_port: DEFAULT_HLS_PORT,
            webrtc_port: DEFAULT_WEBRTC_PORT,
            api_port: 9997,
            listen_addr: "0.0.0.0".into(),
            path_live_name: "live".into(),
            path_live_source: "publisher".into(),
        }
    }
}

impl MediamtxConfig {
    pub fn to_yml(&self) -> String {
        // MediaMTX v1.18 uses YAML. Unknown top-level fields cause crash.
        // Minimal working config: just paths. Everything else has good defaults.
        // Default RTSP port is 8554, RTMP 1935, HLS 8888, WebRTC 8889.
        format!(
"paths:
  all_others:
"
        )
    }

    pub fn rtsp_url(&self, stream: &str) -> String {
        format!("rtsp://127.0.0.1:{}/{}", self.rtsp_port, stream)
    }
    pub fn rtmp_url(&self, stream: &str) -> String {
        format!("rtmp://127.0.0.1:{}/{}", self.rtmp_port, stream)
    }
    pub fn webrtc_url(&self) -> String {
        format!("http://127.0.0.1:{}", self.webrtc_port)
    }
    pub fn hls_url(&self, stream: &str) -> String {
        format!("http://127.0.0.1:{}/{stream}/index.m3u8", self.hls_port, stream = stream)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct MediamtxStatus {
    pub active: bool,
    pub config: Option<MediamtxConfig>,
    pub start_time_ms: Option<u64>,
    pub error: Option<String>,
}

#[derive(Clone)]
pub struct MediamtxManager {
    process: Arc<Mutex<Option<Child>>>,
    config: Arc<Mutex<Option<MediamtxConfig>>>,
    exe_path: PathBuf,
}

impl MediamtxManager {
    pub fn new(exe_path: PathBuf) -> Self {
        Self {
            process: Arc::new(Mutex::new(None)),
            config: Arc::new(Mutex::new(None)),
            exe_path,
        }
    }

    pub fn generate_config(&self, cfg: &MediamtxConfig, out_path: &Path) -> QuantumResult<PathBuf> {
        let yml = cfg.to_yml();
        let mut f = std::fs::File::create(out_path)?;
        f.write_all(yml.as_bytes())?;
        Ok(out_path.to_path_buf())
    }

    pub fn start(&self, cfg: MediamtxConfig, data_dir: &Path) -> QuantumResult<()> {
        self.stop();

        std::fs::create_dir_all(data_dir)?;
        let cfg_path = data_dir.join(format!("mediamtx-{}.yml", cfg.rtsp_port));
        self.generate_config(&cfg, &cfg_path)?;

        let mut cmd = Command::new(&self.exe_path);
        cmd.arg(&cfg_path)
            .current_dir(data_dir)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(0x08000000);
        }

        let child = cmd.spawn()
            .map_err(|e| QuantumError::SpawnFailed(format!("mediamtx: {}", e)))?;

        // Give it a moment to bind ports
        std::thread::sleep(std::time::Duration::from_millis(1500));

        let mut proc = self.process.lock().unwrap();
        *proc = Some(child);

        let mut conf = self.config.lock().unwrap();
        *conf = Some(cfg);

        Ok(())
    }

    pub fn stop(&self) {
        let mut proc = self.process.lock().unwrap();
        if let Some(mut child) = proc.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }

    pub fn status(&self) -> MediamtxStatus {
        let mut proc = self.process.lock().unwrap();
        let active = proc.as_mut().map(|c| c.try_wait().map(|o| o.is_none()).unwrap_or(false)).unwrap_or(false);
        let cfg = self.config.lock().unwrap().clone();
        MediamtxStatus {
            active,
            config: cfg,
            start_time_ms: None,
            error: None,
        }
    }

    pub fn is_running(&self) -> bool {
        self.status().active
    }
}
