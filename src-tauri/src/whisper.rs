//! Whisper CLI wrapper - local speech-to-text.
//! 四海 uses whisper.cpp with ggml-base model.

use serde::{Deserialize, Serialize};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::Duration;

use crate::error::{QuantumError, QuantumResult};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WhisperSegment {
    pub start: f64,   // seconds
    pub end: f64,     // seconds
    pub text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WhisperResult {
    pub full_text: String,
    pub segments: Vec<WhisperSegment>,
    pub processing_time_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WhisperConfig {
    pub threads: u32,
    pub language: String,  // "auto" or ISO code
    pub beam_size: u32,
    pub model: String,     // "base", "small", "medium", ...
}

impl Default for WhisperConfig {
    fn default() -> Self {
        Self {
            threads: 4,
            language: "zh".into(),
            beam_size: 5,
            model: "base".into(),
        }
    }
}

pub struct WhisperRunner {
    exe_path: PathBuf,
    model_path: PathBuf,
}

impl WhisperRunner {
    pub fn new(exe_path: PathBuf, model_path: PathBuf) -> Self {
        Self { exe_path, model_path }
    }

    pub fn version(&self) -> QuantumResult<String> {
        let output = Command::new(&self.exe_path)
            .arg("--help")
            .output()
            .map_err(|e| QuantumError::SpawnFailed(format!("whisper-cli: {}", e)))?;

        let text = String::from_utf8_lossy(if output.stdout.is_empty() { &output.stderr } else { &output.stdout });
        Ok(text.lines().next().unwrap_or("whisper-cli").to_string())
    }

    pub fn transcribe_file<P: AsRef<Path>>(&self, input: P, cfg: &WhisperConfig) -> QuantumResult<WhisperResult> {
        let start = std::time::Instant::now();
        let input = input.as_ref();

        if !input.exists() {
            return Err(QuantumError::Other(format!("input not found: {:?}", input)));
        }
        if !self.exe_path.exists() {
            return Err(QuantumError::BinaryNotFound(format!("whisper-cli not at {:?}", self.exe_path)));
        }
        if !self.model_path.exists() {
            return Err(QuantumError::BinaryNotFound(format!("model not at {:?}", self.model_path)));
        }

        let mut args = vec![
            "-m".to_string(), self.model_path.to_string_lossy().into_owned(),
            "-t".to_string(), cfg.threads.to_string(),
            "-b".to_string(), cfg.beam_size.to_string(),
            "-p".to_string(), "1".to_string(),
            "-f".to_string(), "txt".to_string(),
            "-f".to_string(), "vtt".to_string(),
        ];
        if cfg.language != "auto" {
            args.push("-l".to_string());
            args.push(cfg.language.clone());
        }
        args.push(input.to_string_lossy().into_owned());

        let mut cmd = Command::new(&self.exe_path);
        cmd.args(&args)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(0x08000000);
        }

        let mut child = cmd.spawn().map_err(|e| QuantumError::SpawnFailed(format!("whisper-cli: {}", e)))?;

        let stdout = child.stdout.take().unwrap();
        let stderr = child.stderr.take().unwrap();

        // Parse progress from stderr, text from stdout
        let mut segments = Vec::new();
        let mut full_text = String::new();

        let stdout_thread = thread::spawn(move || {
            let reader = BufReader::new(stdout);
            let mut text_buf = String::new();
            for line in reader.lines().flatten() {
                text_buf.push_str(&line);
                text_buf.push('\n');
            }
            text_buf
        });

        // Wait for child
        let status = child.wait().map_err(|e| QuantumError::Io(e))?;
        let _stderr_text = String::from_utf8_lossy(&stdout_thread.join().unwrap_or_default().into_bytes()).to_string();
        let _ = stderr;

        if !status.success() {
            return Err(QuantumError::ProcessExited {
                code: status.code().unwrap_or(-1),
                stderr: "whisper-cli failed".into(),
            });
        }

        // whisper-cli writes a .txt file next to input — read it
        let output_txt = input.with_extension("txt");
        if output_txt.exists() {
            full_text = std::fs::read_to_string(&output_txt).unwrap_or_default();
            let _ = std::fs::remove_file(&output_txt);
        }
        let output_vtt = input.with_extension("vtt");
        if output_vtt.exists() {
            let vtt = std::fs::read_to_string(&output_vtt).unwrap_or_default();
            segments = parse_vtt_segments(&vtt);
            let _ = std::fs::remove_file(&output_vtt);
        }

        Ok(WhisperResult {
            full_text,
            segments,
            processing_time_ms: start.elapsed().as_millis() as u64,
        })
    }
}

fn parse_vtt_segments(vtt: &str) -> Vec<WhisperSegment> {
    let mut segments = Vec::new();
    for block in vtt.split("\n\n") {
        let mut lines = block.lines();
        let _seq = lines.next(); // 1 or timestamp comment
        let time_line = match lines.next() { Some(t) => t, None => continue };
        let text: String = lines.collect::<Vec<_>>().join("\n");

        // Parse "00:00:00.000 --> 00:00:05.000"
        let parts: Vec<&str> = time_line.split("-->").collect();
        if parts.len() == 2 {
            let start = parse_vtt_time(parts[0].trim());
            let end = parse_vtt_time(parts[1].trim());
            segments.push(WhisperSegment { start, end, text });
        }
    }
    segments
}

fn parse_vtt_time(s: &str) -> f64 {
    // HH:MM:SS.mmm
    let parts: Vec<&str> = s.split(':').collect();
    if parts.len() == 3 {
        let h: f64 = parts[0].parse().unwrap_or(0.0);
        let m: f64 = parts[1].parse().unwrap_or(0.0);
        let se: Vec<&str> = parts[2].split('.').collect();
        let sec: f64 = se[0].parse().unwrap_or(0.0);
        let ms: f64 = se.get(1).and_then(|s| s.parse::<f64>().ok()).unwrap_or(0.0);
        h * 3600.0 + m * 60.0 + sec + ms / 1000.0
    } else {
        0.0
    }
}
