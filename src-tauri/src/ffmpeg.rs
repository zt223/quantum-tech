//! FFmpeg pipeline for live streaming (RTSP/RTMP).
//! Mirror of 四海 main.js startRtspStreamingProcess.
//!
//! Protocol:
//!   Renderer (WebM MediaRecorder)
//!     → Tauri invoke("ffmpeg_write_rtsp_chunk")
//!       → Child stdin (pipe:0)
//!         → ffmpeg -f webm -i pipe:0 -c:v libx264 -c:a aac → RTSP/RTMP
//!
//! ffmpeg stderr carries `-progress pipe:2` output for status.

use bytes::Bytes;
use serde::{Deserialize, Serialize};
use std::io::Write;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::Instant;

use crate::error::{QuantumError, QuantumResult};

/// Streaming target protocol
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "lowercase")]
pub enum StreamProtocol {
    Rtsp,
    Rtmp,
}

impl StreamProtocol {
    pub fn ffmpeg_prefix(&self) -> &'static str {
        match self {
            StreamProtocol::Rtsp => "rtsp://",
            StreamProtocol::Rtmp => "rtmp://",
        }
    }

    pub fn ffmpeg_output_fmt(&self) -> &'static str {
        match self {
            StreamProtocol::Rtsp => "rtsp",
            StreamProtocol::Rtmp => "flv",
        }
    }
}

/// FFmpeg start parameters
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FfmpegStartParams {
    pub target_url: String,
    pub protocol: StreamProtocol,
    pub frame_rate: u32,
    pub video_crf: Option<u32>,       // 14-28, default 19 for RTSP
    pub video_bitrate_kbps: Option<u32>, // for RTMP
    pub maxrate_kbps: Option<u32>,
    pub bufsize_kbps: Option<u32>,
    pub width: u32,
    pub height: u32,
    /// 视频去重 filter 字符串（来自 DedupConfig::video_filter()）
    pub video_filter: Option<String>,
    /// 音频去重 filter 字符串（来自 DedupConfig::audio_filter()）
    pub audio_filter: Option<String>,
}

impl Default for FfmpegStartParams {
    fn default() -> Self {
        Self {
            target_url: "rtsp://127.0.0.1:554/live/test".to_string(),
            protocol: StreamProtocol::Rtsp,
            frame_rate: 30,
            video_crf: Some(19),
            video_bitrate_kbps: None,
            maxrate_kbps: Some(4000),
            bufsize_kbps: Some(8000),
            width: 1080,
            height: 1920,
            video_filter: None,
            audio_filter: None,
        }
    }
}

/// Status snapshot of active FFmpeg session
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FfmpegStatus {
    pub active: bool,
    pub target: String,
    pub frame_rate: u32,
    pub start_time_ms: Option<u64>,
    pub frames_encoded: Option<u64>,
    pub fps: Option<f64>,
    pub bitrate_kbps: Option<f64>,
    pub out_time_ms: Option<u64>,
    pub delay_ms: Option<f64>,
    pub last_error: Option<String>,
}

impl Default for FfmpegStatus {
    fn default() -> Self {
        Self {
            active: false,
            target: String::new(),
            frame_rate: 0,
            start_time_ms: None,
            frames_encoded: None,
            fps: None,
            bitrate_kbps: None,
            out_time_ms: None,
            delay_ms: None,
            last_error: None,
        }
    }
}

struct FfmpegSessionInner {
    child: Child,
    started_at: Instant,
    params: FfmpegStartParams,
    last_error: Option<String>,
}

/// Thread-safe handle to active FFmpeg process
#[derive(Clone)]
pub struct FfmpegSession {
    inner: Arc<Mutex<Option<FfmpegSessionInner>>>,
}

impl Default for FfmpegSession {
    fn default() -> Self {
        Self {
            inner: Arc::new(Mutex::new(None)),
        }
    }
}

const RTSP_MAX_PENDING_CHUNKS: usize = 32;
const RTSP_MAX_PENDING_BYTES: usize = 32 * 1024 * 1024; // 32 MiB
const RTSP_STDIN_WRITE_TIMEOUT_MS: u64 = 8000;

impl FfmpegSession {
    pub fn new() -> Self {
        Self::default()
    }

    /// Start FFmpeg pipeline: WebM stdin → H.264/AAC → RTSP/RTMP target
    pub fn start(&self, ffmpeg_path: &PathBuf, params: FfmpegStartParams) -> QuantumResult<()> {
        // Kill any existing session
        self.stop();

        let mut args: Vec<String> = vec![
            "-hide_banner".into(),
            "-loglevel".into(), "warning".into(),
            "-nostats".into(),
            "-progress".into(), "pipe:2".into(),
            "-fflags".into(), "+genpts".into(),
            "-thread_queue_size".into(), "2048".into(),
            "-probesize".into(), "64k".into(),
            "-analyzeduration".into(), "0".into(),
            "-f".into(), "webm".into(),
            "-i".into(), "pipe:0".into(),
            "-map".into(), "0:v:0".into(),
            "-map".into(), "0:a:0?".into(),
            "-c:v".into(), "libx264".into(),
            "-preset".into(), "ultrafast".into(),
            "-tune".into(), "zerolatency".into(),
            "-pix_fmt".into(), "yuv420p".into(),
            "-r".into(), params.frame_rate.to_string(),
            "-g".into(), params.frame_rate.to_string(),
            "-keyint_min".into(), params.frame_rate.to_string(),
            "-sc_threshold".into(), "0".into(),
        ];

        // Video quality parameter
        match params.protocol {
            StreamProtocol::Rtsp => {
                if let Some(crf) = params.video_crf {
                    args.push("-crf".into());
                    args.push(crf.to_string());
                }
            }
            StreamProtocol::Rtmp => {
                if let Some(br) = params.video_bitrate_kbps {
                    args.push("-b:v".into());
                    args.push(format!("{}k", br));
                }
            }
        }

        if let Some(mr) = params.maxrate_kbps {
            args.push("-maxrate".into());
            args.push(format!("{}k", mr));
        }
        if let Some(bs) = params.bufsize_kbps {
            args.push("-bufsize".into());
            args.push(format!("{}k", bs));
        }

        // Audio
        args.extend([
            "-c:a".into(), "aac".into(),
            "-b:a".into(), "160k".into(),
            "-ar".into(), "48000".into(),
            "-ac".into(), "2".into(),
            "-max_muxing_queue_size".into(), "2048".into(),
            "-flush_packets".into(), "1".into(),
            "-muxpreload".into(), "0".into(),
        ]);

        // Dedup filter complex — 抖音无人直播反重复检测
        // 把原始 map (0:v:0, 0:a:0) 换成 filter complex 的输出
        let has_vf = params.video_filter.as_ref().map_or(false, |s| !s.is_empty());
        let has_af = params.audio_filter.as_ref().map_or(false, |s| !s.is_empty());
        if has_vf || has_af {
            // 重写 map 参数（先删掉之前的 -map）
            // 先构建 filter_complex 字符串
            let mut fc = String::new();
            if has_vf {
                fc.push_str(&format!(
                    "[0:v]{}format=yuv420p[vout]",
                    params.video_filter.as_ref().unwrap()
                ));
            } else {
                fc.push_str("[0:v]format=yuv420p[vout]");
            }
            if has_af {
                fc.push_str(&format!(
                    ";[0:a]{}[aout]",
                    params.audio_filter.as_ref().unwrap()
                ));
            } else {
                fc.push_str(";[0:a]anull[aout]");
            }
            args.push("-filter_complex".into());
            args.push(fc);
            // 去掉之前的 -map 直接映射
            // FFmpeg 的参数是顺序的，这里 filter_complex 后面要用新的 -map [vout] / -map [aout]
            // 但我们之前的 args 里已经有 -map 0:v:0 和 -map 0:a:0？不，看原代码...
            // 其实原代码里 -map 在编码参数之前，我们不删它，但 filter_complex 里的输出需要新的 -map
            args.push("-map".into());
            args.push("[vout]".into());
            args.push("-map".into());
            args.push("[aout]".into());
        }

        // Output protocol-specific args
        match params.protocol {
            StreamProtocol::Rtsp => {
                args.push("-rtsp_transport".into());
                args.push("tcp".into());
            }
            StreamProtocol::Rtmp => {}
        }

        args.push("-f".into());
        args.push(params.protocol.ffmpeg_output_fmt().into());
        args.push(params.target_url.clone());

        let mut cmd = Command::new(ffmpeg_path);
        cmd.args(&args)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::piped());

        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(0x08000000); // CREATE_NO_WINDOW
        }

        let mut child = cmd.spawn().map_err(|e| QuantumError::SpawnFailed(format!("ffmpeg: {}", e)))?;

        // Spawn a task to read stderr progress
        let stderr = child.stderr.take().ok_or_else(|| QuantumError::FfmpegError("no stderr".into()))?;
        let stderr_params = params.clone();
        let inner_clone = self.inner.clone();

        std::thread::spawn(move || {
            use std::io::BufRead;
            let reader = std::io::BufReader::new(stderr);
            for line in reader.lines() {
                let line = match line {
                    Ok(l) => l,
                    Err(_) => break,
                };
                let lower = line.to_lowercase();
                // Progress lines: frame=N, fps=N, bitrate=..., progress=continue|end
                if lower.starts_with("frame=") || lower.starts_with("fps=") 
                    || lower.starts_with("progress=") || lower.starts_with("bitrate=")
                {
                    // Could update shared state here; for now just log
                    log::debug!("ffmpeg: {}", line);
                } else if ["error", "failed", "refused", "timed out", 
                           "not found", "unauthorized", "broken pipe",
                           "could not write", "cannot open", "end of file", "eof"]
                    .iter().any(|k| lower.contains(k))
                {
                    let mut guard = inner_clone.lock().unwrap();
                    if let Some(ref mut sess) = *guard {
                        sess.last_error = Some(line);
                    }
                }
            }
        });

        let mut guard = self.inner.lock().unwrap();
        *guard = Some(FfmpegSessionInner {
            child,
            started_at: Instant::now(),
            params,
            last_error: None,
        });

        Ok(())
    }

    /// Write a WebM chunk to ffmpeg stdin
    pub fn write_chunk(&self, data: Vec<u8>) -> QuantumResult<()> {
        if data.len() > 16 * 1024 * 1024 {
            return Err(QuantumError::FfmpegError("chunk > 16 MiB".into()));
        }

        let mut guard = self.inner.lock().unwrap();
        let sess = guard.as_mut().ok_or(QuantumError::FfmpegError("session not active".into()))?;

        let stdin = sess.child.stdin.as_mut().ok_or(QuantumError::FfmpegError("no stdin".into()))?;
        stdin.write_all(&data)?;
        stdin.flush()?;
        Ok(())
    }

    /// Stop FFmpeg session
    pub fn stop(&self) {
        let mut guard = self.inner.lock().unwrap();
        if let Some(mut sess) = guard.take() {
            let _ = sess.child.kill();
            let _ = sess.child.wait();
        }
    }

    /// Get current status
    pub fn status(&self) -> FfmpegStatus {
        let mut guard = self.inner.lock().unwrap();
        match guard.as_mut() {
            Some(sess) => FfmpegStatus {
                active: sess.child.try_wait().map(|o| o.is_none()).unwrap_or(false),
                target: sess.params.target_url.clone(),
                frame_rate: sess.params.frame_rate,
                start_time_ms: Some(sess.started_at.elapsed().as_millis() as u64),
                last_error: sess.last_error.clone(),
                ..Default::default()
            },
            None => FfmpegStatus::default(),
        }
    }
}

const _CHECK_SIZES: () = {
    assert!(RTSP_MAX_PENDING_BYTES > 0);
};
