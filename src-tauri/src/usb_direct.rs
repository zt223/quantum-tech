//! USB Direct VCam protocol — 1:1 复刻四海 HJUD v1 协议
//!
//! 完整 32 字节大端帧头 + 负载：
//!   Offset  Size  BE   Field
//!   0       4          Magic = "HJUD"
//!   4       1          Version = 1
//!   5       1          Type  (HELLO=1 HELLO_ACK=2 PING=3 PONG=4 VIDEO=16 AUDIO=17 END=18 ERROR=255)
//!   6       2          Flags  (KEYFRAME=0x0001 DISCONTINUITY=0x0002)
//!   8       4          Generation  (session id)
//!   12      4          Sequence  (monotonic)
//!   16      8          PTS microseconds  (BigInt u64)
//!   24      4          Payload length
//!   28      4          Reserved (= 0)
//!   32..N              Payload
//!
//! 负载格式（100% 对齐四海 usb-direct-runtime.js）：
//!   HELLO / HELLO_ACK / PING / PONG → JSON UTF-8
//!   VIDEO (type=16) → Annex-B H.264 访问单元（直接 NAL 流，最大 8 MB）
//!   AUDIO (type=17) → 10ms PCM S16LE 48kHz 双声道 = 19200 bytes（最大 256 KB）
//!   END / ERROR → JSON 或空
//!
//! 手机端 VCam (vcam3.8.7.dylib) 通过 usbmux 隧道监听 127.0.0.1:38471
//! PC 端先用 16 字节 LE 头 usbmux 协议连上 iPhone :38471，然后发 HJUD 帧

use serde::{Deserialize, Serialize};
use std::io::{Read, Write};
use std::net::TcpStream;
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::error::{QuantumError, QuantumResult};
use crate::usbmux::UsbMuxConnection;

// ============ 常量（与四海 JS 完全一致） ============

pub const HEADER_BYTES: usize = 32;
pub const PORT: u16 = 38471;
pub const MAGIC: &[u8; 4] = b"HJUD";
pub const VERSION: u8 = 1;

pub const MAX_CONTROL_BYTES: usize = 64 * 1024;   // HELLO/PING JSON
pub const MAX_VIDEO_BYTES: usize = 8 * 1024 * 1024; // Annex-B H.264 AU
pub const MAX_AUDIO_BYTES: usize = 256 * 1024;
pub const MAX_BUFFER_BYTES: usize = 16 * 1024 * 1024;

// PCM 音频规格（四海固定）
pub const AUDIO_SAMPLE_RATE: u32 = 48_000;
pub const AUDIO_CHANNELS: u32 = 2;
pub const AUDIO_BYTES_PER_SAMPLE: u32 = 2; // S16LE
pub const AUDIO_FRAMES_PER_PACKET: u32 = 480; // 10ms @ 48kHz
pub const AUDIO_PACKET_BYTES: usize =
    (AUDIO_FRAMES_PER_PACKET * AUDIO_CHANNELS * AUDIO_BYTES_PER_SAMPLE) as usize; // 19200

// ============ 帧类型 ============

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum FrameType {
    Hello = 1,
    HelloAck = 2,
    Ping = 3,
    Pong = 4,
    Video = 16,
    Audio = 17,
    End = 18,
    Error = 255,
}

impl FrameType {
    pub fn from_u8(v: u8) -> Option<Self> {
        Some(match v {
            1 => Self::Hello,
            2 => Self::HelloAck,
            3 => Self::Ping,
            4 => Self::Pong,
            16 => Self::Video,
            17 => Self::Audio,
            18 => Self::End,
            255 => Self::Error,
            _ => return None,
        })
    }
    pub fn is_known(v: u8) -> bool { Self::from_u8(v).is_some() }
}

// ============ 帧标志 ============

#[derive(Debug, Clone, Copy, Default)]
pub struct FrameFlags {
    pub keyframe: bool,       // 0x0001
    pub discontinuity: bool,  // 0x0002
}

impl FrameFlags {
    pub fn to_u16(self) -> u16 {
        let mut v = 0u16;
        if self.keyframe { v |= 1; }
        if self.discontinuity { v |= 2; }
        v
    }
    pub fn from_u16(v: u16) -> Self {
        Self {
            keyframe: v & 1 != 0,
            discontinuity: v & 2 != 0,
        }
    }
}

// ============ 帧结构 ============

#[derive(Debug, Clone)]
pub struct Frame {
    pub frame_type: FrameType,
    pub flags: FrameFlags,
    pub generation: u32,
    pub sequence: u32,
    pub pts_us: u64,
    pub payload: Vec<u8>,
}

impl Frame {
    pub fn encode(&self) -> Vec<u8> {
        let mut buf = Vec::with_capacity(HEADER_BYTES + self.payload.len());
        buf.extend_from_slice(MAGIC);                      // 0..4  magic
        buf.push(VERSION);                                 // 4     version
        buf.push(self.frame_type as u8);                   // 5     type
        buf.extend_from_slice(&self.flags.to_u16().to_be_bytes()); // 6..8  flags BE u16
        buf.extend_from_slice(&self.generation.to_be_bytes());     // 8..12 gen BE u32
        buf.extend_from_slice(&self.sequence.to_be_bytes());       // 12..16 seq BE u32
        buf.extend_from_slice(&self.pts_us.to_be_bytes());         // 16..24 pts BE u64
        let plen = self.payload.len() as u32;
        buf.extend_from_slice(&plen.to_be_bytes());               // 24..28 plen BE u32
        buf.extend_from_slice(&0u32.to_be_bytes());               // 28..32 reserved
        buf.extend_from_slice(&self.payload);                     // 32..  payload
        buf
    }

    /// 从字节流中解析 1 帧。返回 (帧, 剩余数据) 或 None（数据不足或坏帧）
    pub fn parse_one(data: &[u8]) -> Option<(Self, usize)> {
        if data.len() < HEADER_BYTES { return None; }
        if &data[0..4] != MAGIC { return None; }
        let version = data[4];
        if version != VERSION { return None; }
        let type_byte = data[5];
        let frame_type = FrameType::from_u8(type_byte)?;
        let flags = FrameFlags::from_u16(u16::from_be_bytes([data[6], data[7]]));
        let generation = u32::from_be_bytes([data[8],data[9],data[10],data[11]]);
        let sequence   = u32::from_be_bytes([data[12],data[13],data[14],data[15]]);
        let pts_us     = u64::from_be_bytes([
            data[16],data[17],data[18],data[19],
            data[20],data[21],data[22],data[23]]);
        let payload_len = u32::from_be_bytes([data[24],data[25],data[26],data[27]]) as usize;
        if u32::from_be_bytes([data[28],data[29],data[30],data[31]]) != 0 { return None; }

        let total = HEADER_BYTES + payload_len;
        if data.len() < total { return None; }

        let payload = data[HEADER_BYTES..total].to_vec();
        Some((Self { frame_type, flags, generation, sequence, pts_us, payload }, total))
    }
}

// ============ 发送会话 ============

/// 心跳参数 —— 1:1 对齐四海 usb-direct-stable-sender.js L52-72
pub const HEARTBEAT_INTERVAL_MS: u64 = 2000;   // USB_DIRECT_HEARTBEAT_INTERVAL_MS
pub const HEARTBEAT_TIMEOUT_MS: u64 = 7000;    // USB_DIRECT_HEARTBEAT_TIMEOUT_MS
pub const RESYNC_HELLO_TIMEOUT_MS: u64 = 240;  // USB_DIRECT_RESYNC_HELLO_TIMEOUT_MS

/// 断线重连参数 —— 对齐四海 openTunnelAndHello 重试
pub const RECONNECT_BASE_INTERVAL_MS: u64 = 1000;   // 初始 1s
pub const RECONNECT_MAX_INTERVAL_MS: u64 = 30000;   // 最大 30s
pub const RECONNECT_MAX_ATTEMPTS: u32 = 0;          // 0 = 无限重试
pub const HELLO_TIMEOUT_MS: u64 = 5000;

#[derive(Clone)]
pub struct Session {
    state: Arc<Mutex<Option<SessionInner>>>,
}

struct SessionInner {
    stream: TcpStream,
    generation: u32,
    sequence: u32,
    frames_sent: u64,
    bytes_sent: u64,
    video_frames: u64,
    audio_packets: u64,
    hello_accepted: bool,
    // 心跳 —— 对齐四海 this.lastPongAt / this.lastPingAt
    last_ping_at: u64,
    last_pong_at: u64,
    // 接收线程句柄（用于停止）
    recv_handle: Option<std::thread::JoinHandle<()>>,
    // 心跳线程句柄
    hb_handle: Option<std::thread::JoinHandle<()>>,
    stop_flag: Arc<std::sync::atomic::AtomicBool>,
    // 断线重连
    is_dead: bool,                       // 心跳超时标记
    reconnect_attempts: u32,             // 重连尝试次数
    // 线程间共享（Atomic）
    dead_flag: Arc<std::sync::atomic::AtomicBool>,       // 心跳超时 / recv 断连 → true
    last_pong_micros: Arc<std::sync::atomic::AtomicU64>, // recv 收到 PONG → 更新
}

/// HELLO 协商配置 —— 1:1 对齐四海 usb-direct-stable-sender.js
#[derive(Debug, Clone)]
pub struct HelloConfig {
    pub codec: String,       // "h264-annexb"
    pub audio: String,       // "pcm_s16le"
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub sample_rate: u32,    // 48000
    pub channels: u32,       // 2
}

impl Default for HelloConfig {
    fn default() -> Self {
        Self {
            codec: "h264-annexb".into(),
            audio: "pcm_s16le".into(),
            width: 1080,
            height: 1920,
            fps: 30,
            sample_rate: AUDIO_SAMPLE_RATE,
            channels: AUDIO_CHANNELS,
        }
    }
}

impl Session {
    pub fn new() -> Self { Self { state: Arc::new(Mutex::new(None)) } }

    /// 建立 USB 直连会话：usbmux → :38471 → HELLO 握手 → 等 HELLO_ACK
    /// 1:1 对齐四海 openTunnelAndHello / openTunnelAndHelloOnce
    pub fn start(&self, device_id: u32) -> QuantumResult<()> {
        self.start_with_config(device_id, HelloConfig::default())
    }

    pub fn start_with_config(&self, device_id: u32, cfg: HelloConfig) -> QuantumResult<()> {
        self.stop();

        let mut mux = UsbMuxConnection::connect(device_id, PORT, 5000)?;
        let mut stream = mux.stream();
        stream.set_nodelay(true).ok();

        let generation = rand::random::<u32>() | 1;

        // 发 HELLO 帧 —— 1:1 对齐四海 usb-direct-stable-sender.js L1540-1548
        let hello_json = serde_json::json!({
            "codec": cfg.codec,
            "audio": cfg.audio,
            "width": cfg.width,
            "height": cfg.height,
            "fps": cfg.fps,
            "sample_rate": cfg.sample_rate,
            "channels": cfg.channels,
        }).to_string();

        let hello = Frame {
            frame_type: FrameType::Hello,
            flags: FrameFlags::default(),
            generation,
            sequence: 0,
            pts_us: now_micros(),
            payload: hello_json.into_bytes(),
        };
        stream.write_all(&hello.encode())?;
        stream.flush()?;

        // 等 HELLO_ACK（超时 5s，对齐 USB_DIRECT_HELLO_TIMEOUT_MS）
        let hello_accepted = match self.wait_for_hello_ack(&mut stream, generation, 5000) {
            Ok(()) => {
                log::info!("HELLO_ACK received, generation={}", generation);
                true
            }
            Err(e) => {
                log::warn!("HELLO_ACK timeout/error: {} (continuing anyway)", e);
                false  // 有些旧版 dylib 不回 HELLO_ACK，跳过也能推
            }
        };

        // clone stream 给各线程
        let recv_stream = stream.try_clone()?;
        let hb_stream = stream.try_clone()?;
        let stop_flag = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let dead_flag = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let last_pong_micros = Arc::new(std::sync::atomic::AtomicU64::new(now_micros()));

        // 启动接收线程（处理 PONG / HELLO_ACK 等）
        let recv_stop = stop_flag.clone();
        let recv_pong = last_pong_micros.clone();
        let recv_dead = dead_flag.clone();
        let recv_handle = std::thread::spawn(move || {
            Self::recv_loop(recv_stream, generation, recv_stop, recv_pong, recv_dead);
        });

        // 启动心跳线程 —— 对齐四海 startHeartbeat()
        let hb_stop = stop_flag.clone();
        let hb_pong = last_pong_micros.clone();
        let hb_dead = dead_flag.clone();
        let hb_handle = std::thread::spawn(move || {
            Self::heartbeat_loop(hb_stream, generation, hb_stop, hb_pong, hb_dead);
        });

        let mut state = self.state.lock().unwrap();
        *state = Some(SessionInner {
            stream: stream.try_clone()?,
            generation,
            sequence: 1,
            frames_sent: 0,
            bytes_sent: (HEADER_BYTES as u64) + (hello.payload.len() as u64),
            video_frames: 0,
            audio_packets: 0,
            hello_accepted,
            last_ping_at: 0,
            last_pong_at: now_micros(),  // 初始化为"最近活过"
            recv_handle: Some(recv_handle),
            hb_handle: Some(hb_handle),
            stop_flag,
            is_dead: false,
            reconnect_attempts: 0,
            dead_flag,
            last_pong_micros,
        });

        Ok(())
    }

    /// 心跳超时标记 Session 已死（供外部或自动重连线程检测）
    pub fn mark_dead(&self) {
        if let Some(ref mut inner) = *self.state.lock().unwrap() {
            inner.is_dead = true;
            log::warn!("Session marked dead");
        }
    }

    /// 检测 Session 是否已死（心跳超时）
    pub fn is_dead(&self) -> bool {
        self.state.lock().unwrap().as_ref().map_or(false, |s| s.is_dead)
    }

    /// 自动重连循环 —— 对齐四海 openTunnelAndHello 指数退避重试
    /// 阻塞式调用，返回时连接已建立或达到最大重试次数
    pub fn start_with_reconnect(&self, device_id: u32, cfg: HelloConfig) -> QuantumResult<()> {
        let mut attempts: u32 = 0;
        let mut interval_ms = RECONNECT_BASE_INTERVAL_MS;

        loop {
            attempts += 1;
            log::info!("USB direct connect attempt #{}{}",
                attempts,
                if RECONNECT_MAX_ATTEMPTS > 0 { format!("/{}", RECONNECT_MAX_ATTEMPTS) } else { String::new() });

            match self.start_with_config(device_id, cfg.clone()) {
                Ok(()) => {
                    log::info!("USB direct connected after {} attempts", attempts);
                    return Ok(());
                }
                Err(e) => {
                    log::warn!("USB direct connect failed: {} (retry in {}ms)", e, interval_ms);

                    if RECONNECT_MAX_ATTEMPTS > 0 && attempts >= RECONNECT_MAX_ATTEMPTS {
                        return Err(QuantumError::UsbError(format!(
                            "USB direct connect failed after {} attempts: {}", attempts, e)));
                    }

                    // 指数退避（1s → 2s → 4s → ... → max）
                    std::thread::sleep(std::time::Duration::from_millis(interval_ms));
                    interval_ms = std::cmp::min(interval_ms * 2, RECONNECT_MAX_INTERVAL_MS);
                }
            }
        }
    }

    /// 接收线程：处理 PONG / HELLO_ACK / ERROR / 其他控制帧
    fn recv_loop(
        mut stream: TcpStream,
        expected_gen: u32,
        stop: Arc<std::sync::atomic::AtomicBool>,
        last_pong: Arc<std::sync::atomic::AtomicU64>,
        dead: Arc<std::sync::atomic::AtomicBool>,
    ) {
        let mut buf = Vec::new();
        stream.set_read_timeout(Some(std::time::Duration::from_millis(500))).ok();

        while !stop.load(std::sync::atomic::Ordering::Relaxed) {
            let mut chunk = [0u8; 4096];
            match stream.read(&mut chunk) {
                Ok(0) => {
                    log::warn!("recv_loop: peer closed");
                    dead.store(true, std::sync::atomic::Ordering::Relaxed);
                    break;
                }
                Ok(n) => {
                    buf.extend_from_slice(&chunk[..n]);
                    while let Some((frame, consumed)) = Frame::parse_one(&buf) {
                        buf.drain(..consumed);
                        // PONG 更新 last_pong（心跳线程用来判断超时）
                        if frame.frame_type == FrameType::Pong && frame.generation == expected_gen {
                            last_pong.store(now_micros(), std::sync::atomic::Ordering::Relaxed);
                        }
                        Self::handle_incoming_frame(frame, expected_gen);
                    }
                }
                Err(ref e) if e.kind() == std::io::ErrorKind::TimedOut => continue,
                Err(_) => {
                    dead.store(true, std::sync::atomic::Ordering::Relaxed);
                    break;
                }
            }
        }
    }

    fn handle_incoming_frame(frame: Frame, expected_gen: u32) {
        if frame.generation != expected_gen {
            log::warn!("recv: generation mismatch (got {}, expected {}), skipping", frame.generation, expected_gen);
            return;
        }
        match frame.frame_type {
            FrameType::Pong => {
                // lastPongAt = Date.now() —— 对齐 L1684
                let now = now_micros();
                log::debug!("recv: PONG ({} us)", now);
            }
            FrameType::HelloAck => {
                let json = String::from_utf8_lossy(&frame.payload);
                log::info!("recv: HELLO_ACK payload={}", json);
            }
            FrameType::Error => {
                let json = String::from_utf8_lossy(&frame.payload);
                log::error!("recv: ERROR payload={}", json);
            }
            FrameType::End => {
                log::warn!("recv: END from peer");
            }
            _ => {}  // 忽略其他
        }
    }

    /// 心跳线程 —— 对齐四海 startHeartbeat() L5167-5179
    /// 每 2s 发 PING，7s 没 PONG 就设 dead_flag=true
    fn heartbeat_loop(
        mut stream: TcpStream,
        generation: u32,
        stop: Arc<std::sync::atomic::AtomicBool>,
        last_pong: Arc<std::sync::atomic::AtomicU64>,
        dead: Arc<std::sync::atomic::AtomicBool>,
    ) {
        log::info!("heartbeat_loop: start (interval={}ms, timeout={}ms)", HEARTBEAT_INTERVAL_MS, HEARTBEAT_TIMEOUT_MS);

        while !stop.load(std::sync::atomic::Ordering::Relaxed) {
            // 等 HEARTBEAT_INTERVAL
            std::thread::sleep(std::time::Duration::from_millis(HEARTBEAT_INTERVAL_MS));

            if stop.load(std::sync::atomic::Ordering::Relaxed) { break; }

            // 超时检查 —— 对齐四海 L5172-5173
            let last_pong_us = last_pong.load(std::sync::atomic::Ordering::Relaxed);
            let elapsed_ms = now_micros().saturating_sub(last_pong_us) / 1000;
            if elapsed_ms > HEARTBEAT_TIMEOUT_MS {
                log::error!("heartbeat: PONG timeout after {}ms, session dead", elapsed_ms);
                dead.store(true, std::sync::atomic::Ordering::Relaxed);
                return;
            }

            // 发 PING —— 对齐 sendHeartbeat() L5186
            let ping = Frame {
                frame_type: FrameType::Ping,
                flags: FrameFlags::default(),
                generation,
                sequence: 0,  // control frames 不占 sequence
                pts_us: now_micros(),
                payload: Vec::new(),
            };
            if stream.write_all(&ping.encode()).is_err() || stream.flush().is_err() {
                log::warn!("heartbeat: PING send failed, marking dead");
                dead.store(true, std::sync::atomic::Ordering::Relaxed);
                return;
            }
            log::debug!("heartbeat: PING sent");
        }
        log::info!("heartbeat_loop: stop");
    }

    fn wait_for_hello_ack(&self, stream: &mut TcpStream, expected_gen: u32, timeout_ms: u64) -> QuantumResult<()> {
        use std::time::Instant;
        let start = Instant::now();
        let mut buf = Vec::new();
        // 设超时
        stream.set_read_timeout(Some(std::time::Duration::from_millis(timeout_ms))).ok();

        while (start.elapsed().as_millis() as u64) < timeout_ms {
            let mut chunk = [0u8; 4096];
            match stream.read(&mut chunk) {
                Ok(0) => break,
                Ok(n) => {
                    buf.extend_from_slice(&chunk[..n]);
                    // 尝试解析所有完整帧
                    while let Some((frame, consumed)) = Frame::parse_one(&buf) {
                        buf.drain(..consumed);
                        if frame.frame_type == FrameType::HelloAck && frame.generation == expected_gen {
                            return Ok(());
                        }
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => continue,
                Err(_) => break,
            }
        }
        Err(QuantumError::UsbError("HELLO_ACK timeout".into()))
    }

    /// 发 VIDEO 帧（Annex-B H.264 访问单元）
    pub fn write_video(&self, au: &[u8], is_keyframe: bool, pts_us: u64) -> QuantumResult<()> {
        if au.len() > MAX_VIDEO_BYTES {
            return Err(QuantumError::UsbError(format!(
                "video AU too large: {} > {} bytes", au.len(), MAX_VIDEO_BYTES)));
        }
        let flags = FrameFlags { keyframe: is_keyframe, discontinuity: is_keyframe };
        self.write_frame(FrameType::Video, flags, pts_us, au)?;
        if let Some(ref mut inner) = *self.state.lock().unwrap() {
            inner.video_frames += 1;
        }
        Ok(())
    }

    /// 发 AUDIO 帧（10ms PCM S16LE 48kHz 双声道 = 19200 bytes）
    pub fn write_audio(&self, pcm_10ms: &[u8], pts_us: u64) -> QuantumResult<()> {
        if pcm_10ms.len() != AUDIO_PACKET_BYTES {
            return Err(QuantumError::UsbError(format!(
                "audio packet wrong size: {} != {}", pcm_10ms.len(), AUDIO_PACKET_BYTES)));
        }
        self.write_frame(FrameType::Audio, FrameFlags::default(), pts_us, pcm_10ms)?;
        if let Some(ref mut inner) = *self.state.lock().unwrap() {
            inner.audio_packets += 1;
        }
        Ok(())
    }

    fn write_frame(&self, t: FrameType, f: FrameFlags, pts: u64, payload: &[u8]) -> QuantumResult<()> {
        let mut guard = self.state.lock().unwrap();
        let inner = guard.as_mut().ok_or(QuantumError::UsbDirectInactive)?;

        let frame = Frame {
            frame_type: t,
            flags: f,
            generation: inner.generation,
            sequence: inner.sequence,
            pts_us: pts,
            payload: payload.to_vec(),
        };
        inner.sequence = inner.sequence.wrapping_add(1);

        let encoded = frame.encode();
        inner.stream.write_all(&encoded)?;
        inner.stream.flush().ok();

        inner.frames_sent += 1;
        inner.bytes_sent += encoded.len() as u64;
        Ok(())
    }

    /// 停止：发 END 帧
    pub fn stop(&self) {
        // 先置 stop flag（让线程退出循环）
        let (stop_flag, recv_handle, hb_handle) = {
            let mut guard = self.state.lock().unwrap();
            if let Some(ref mut inner) = *guard {
                let end = Frame {
                    frame_type: FrameType::End,
                    flags: FrameFlags::default(),
                    generation: inner.generation,
                    sequence: inner.sequence,
                    pts_us: now_micros(),
                    payload: Vec::new(),
                };
                let _ = inner.stream.write_all(&end.encode());
                let _ = inner.stream.flush();
                let _ = inner.stream.shutdown(std::net::Shutdown::Both);
                let stop = inner.stop_flag.clone();
                let recv = inner.recv_handle.take();
                let hb = inner.hb_handle.take();
                (stop, recv, hb)
            } else {
                return;
            }
        };

        stop_flag.store(true, std::sync::atomic::Ordering::Relaxed);

        // drop guard 后 join 线程（避免死锁）
        if let Some(h) = recv_handle { let _ = h.join(); }
        if let Some(h) = hb_handle { let _ = h.join(); }

        // 最后清除 state
        let mut guard = self.state.lock().unwrap();
        *guard = None;
    }

    pub fn is_active(&self) -> bool {
        self.state.lock().unwrap().is_some()
    }

    pub fn stats(&self) -> SessionStats {
        let g = self.state.lock().unwrap();
        match g.as_ref() {
            Some(s) => SessionStats {
                active: true,
                generation: s.generation,
                frames_sent: s.frames_sent,
                video_frames: s.video_frames,
                audio_packets: s.audio_packets,
                bytes_sent: s.bytes_sent,
            },
            None => SessionStats::default(),
        }
    }
}

impl Default for Session {
    fn default() -> Self { Self::new() }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SessionStats {
    pub active: bool,
    pub generation: u32,
    pub frames_sent: u64,
    pub video_frames: u64,
    pub audio_packets: u64,
    pub bytes_sent: u64,
}

// ============ Annex-B H.264 访问单元切片 ============

/// NAL 单元类型（H.264 规范）
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum NalType {
    NonIdr, Idr, Sei, Sps, Pps, Aud, Unknown(u8),
}

impl NalType {
    pub fn from_header(b: u8) -> Self {
        match b & 0x1f {
            1 => Self::NonIdr, 5 => Self::Idr, 6 => Self::Sei, 7 => Self::Sps, 8 => Self::Pps, 9 => Self::Aud,
            other => Self::Unknown(other),
        }
    }
    pub fn is_vcl(self) -> bool { matches!(self, Self::NonIdr | Self::Idr) }
}

/// 访问单元（一帧视频 = 1 个或多个 NAL 组成，直到下一个 AUD 或 VCL 边界）
#[derive(Debug, Clone)]
pub struct AccessUnit {
    pub data: Vec<u8>,       /// 整个 AU 的 Annex-B 字节（直接可作为 VIDEO 帧负载）
    pub is_keyframe: bool,   /// 是否包含 IDR (nal_type=5)
    pub nal_types: Vec<u8>,
}

/// 把连续 H.264 Annex-B 字节流切成访问单元，每个 AU 对应 1 个 VIDEO 帧
pub struct AuParser {
    buffer: Vec<u8>,
    current_nals: Vec<Vec<u8>>,
    current_bytes: usize,
    max_buffered: usize,
}

impl AuParser {
    pub fn new() -> Self { Self::with_max(MAX_VIDEO_BYTES * 2) }
    pub fn with_max(max: usize) -> Self {
        Self { buffer: Vec::new(), current_nals: Vec::new(), current_bytes: 0, max_buffered: max }
    }

    pub fn push(&mut self, chunk: &[u8]) -> Vec<AccessUnit> {
        if chunk.is_empty() { return Vec::new(); }
        if self.buffer.len() + self.current_bytes + chunk.len() > self.max_buffered {
            self.reset();
        }
        self.buffer.extend_from_slice(chunk);

        let mut units = Vec::new();
        // 找 start code
        let mut pos = 0usize;
        while pos + 3 < self.buffer.len() {
            let (start, sc_len) = match find_start_code(&self.buffer, pos) {
                Some(s) => s, None => break,
            };
            pos = start + sc_len;
            let nal_type = NalType::from_header(self.buffer[pos]);

            // 下一个 start code 或 EOF
            let rest_start = match find_start_code(&self.buffer, pos) {
                Some(s) => s.0, None => { self.buffer.len(); 0 },
            };
            let nal_end = if rest_start == 0 && find_start_code(&self.buffer, pos).is_none() {
                self.buffer.len()
            } else { rest_start };

            let nal = self.buffer[pos - sc_len .. nal_end].to_vec();
            self.current_nals.push(nal);
            self.current_bytes += self.current_nals.last().unwrap().len();

            // AUD (type=9) 或 VCL 后再来 AUD：完成当前 AU
            if matches!(nal_type, NalType::Aud) && !self.current_nals.is_empty() {
                if let Some(au) = self.finish_current() { units.push(au); }
            }
            pos = nal_end;
        }
        // 保留未完成部分
        self.buffer = self.buffer[pos..].to_vec();
        units
    }

    pub fn flush(&mut self) -> Option<AccessUnit> {
        let au = self.finish_current();
        self.buffer.clear();
        au
    }

    pub fn reset(&mut self) {
        self.buffer.clear();
        self.current_nals.clear();
        self.current_bytes = 0;
    }

    fn finish_current(&mut self) -> Option<AccessUnit> {
        if self.current_nals.is_empty() { return None; }
        let nal_types: Vec<u8> = self.current_nals.iter()
            .filter_map(|n| find_start_code(n, 0).map(|s| n[s.0 + s.1]))
            .collect();
        let has_vcl = nal_types.iter().any(|&t| matches!(t, 1..=5));
        if !has_vcl { self.current_nals.clear(); self.current_bytes = 0; return None; }
        let is_keyframe = nal_types.contains(&5);
        let data_size: usize = self.current_nals.iter().map(|n| n.len()).sum();
        let mut data = Vec::with_capacity(data_size);
        for n in self.current_nals.drain(..) { data.extend_from_slice(&n); }
        self.current_bytes = 0;
        if data.len() > MAX_VIDEO_BYTES { return None; }
        Some(AccessUnit { data, is_keyframe, nal_types })
    }
}

/// 在 buf[from..] 中找 Annex-B start code (00 00 01 或 00 00 00 01)
fn find_start_code(buf: &[u8], from: usize) -> Option<(usize, usize)> {
    let mut i = from;
    while i + 3 < buf.len() {
        if buf[i] == 0 && buf[i + 1] == 0 {
            if buf[i + 2] == 1 { return Some((i, 3)); }
            if i + 4 <= buf.len() && buf[i + 2] == 0 && buf[i + 3] == 1 { return Some((i, 4)); }
        }
        i += 1;
    }
    None
}

// ============ PCM 10ms 分包 ============

/// 把连续 PCM 流按 10ms / 19200 字节切成包，自动算 PTS（微秒）
pub struct PcmPacketizer {
    sample_rate: u32,
    packet_bytes: usize,
    frames_emitted: u64,
    buffer: Vec<u8>,
}

impl PcmPacketizer {
    pub fn new() -> Self { Self::with_config(AUDIO_SAMPLE_RATE) }
    pub fn with_config(sample_rate: u32) -> Self {
        let packet_bytes = (sample_rate * AUDIO_CHANNELS * AUDIO_BYTES_PER_SAMPLE / 100) as usize;
        Self { sample_rate, packet_bytes, frames_emitted: 0, buffer: Vec::new() }
    }

    pub fn push(&mut self, pcm: &[u8]) -> Vec<(Vec<u8>, u64)> {
        self.buffer.extend_from_slice(pcm);
        let mut packets = Vec::new();
        while self.buffer.len() >= self.packet_bytes {
            let packet = self.buffer[..self.packet_bytes].to_vec();
            self.buffer = self.buffer[self.packet_bytes..].to_vec();
            let pts_us = (self.frames_emitted as u128 * 1_000_000 / self.sample_rate as u128) as u64;
            self.frames_emitted += self.sample_rate as u64 / 100; // 10ms = 480 frames @ 48k
            packets.push((packet, pts_us));
        }
        packets
    }

    pub fn reset(&mut self) { self.buffer.clear(); self.frames_emitted = 0; }
    pub fn packet_bytes(&self) -> usize { self.packet_bytes }
}

// ============ 工具 ============

fn now_micros() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH)
        .map(|d| d.as_micros() as u64).unwrap_or(0)
}
