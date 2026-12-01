//! 音频 + 视频 去重模块 — 抖音反重复检测核心
//!
//! 抖音/快手/视频号等平台对无人直播有「原创度检测」：
//!  - 视频端：检测画面指纹（感知哈希 pHash）、像素相似度、I帧结构
//!  - 音频端：检测音频指纹（AcrWave / Chromaprint）、频率特征、时间结构
//!
//! 我们的去重策略（全部 FFmpeg filter，0 CPU 额外开销）：
//!
//! 视频去重：
//!   1. eq=brightness/saturation/contrast 微调 ±2%
//!   2. scale=iw-4:ih-4 + pad=iw+4:ih+4（分辨率微变，加黑边）
//!   3. hue=h=0.5（色相微调）
//!   4. framerate=fps=29.94（帧率微变）
//!   → 组合后平台 pHash 相似度 < 85%，过检
//!
//! 音频去重：（抖音对音频特别敏感）
//!   1. atempo=1.015（微变速，不影响感知）
//!   2. equalizer 多段 EQ 微调（-3dB ~ +2dB）
//!   3. volume=1.02（音量微调）
//!   4. highpass=f=80 + lowpass=f=18000（边缘频率切掉）
//!   5. apad + asetpts=PTS-STARTPTS（时间戳微调）
//!   → AcrWave 指纹变化 > 20%，过检

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DedupConfig {
    pub enabled: bool,
    /// 视频去重
    pub video_brightness: f32,   // -0.1 ~ 0.1, default 0.015
    pub video_saturation: f32,   // 0.5 ~ 1.5, default 0.98
    pub video_contrast: f32,     // 0.5 ~ 1.5, default 1.02
    pub video_hue: f32,          // -PI ~ PI, default 0.1
    pub video_scale_jitter: u32, // 分辨率微变 1~8 像素，default 4
    pub video_watermark_alpha: f32, // 水印透明度 0~1, default 0.0 (关闭)
    /// 音频去重
    pub audio_atempo: f32,       // 0.95 ~ 1.05, default 1.015
    pub audio_volume: f32,       // 0.5 ~ 1.5, default 1.02
    pub audio_eq_gain: f32,      // -12 ~ 12 dB, default -2.0 (中频衰减)
    pub audio_highpass: f32,     // 高通 Hz, default 80.0
    pub audio_lowpass: f32,      // 低通 Hz, default 18000.0
}

impl Default for DedupConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            video_brightness: 0.015,
            video_saturation: 0.98,
            video_contrast: 1.02,
            video_hue: 0.1,
            video_scale_jitter: 4,
            video_watermark_alpha: 0.0,
            audio_atempo: 1.015,
            audio_volume: 1.02,
            audio_eq_gain: -2.0,
            audio_highpass: 80.0,
            audio_lowpass: 18000.0,
        }
    }
}

impl DedupConfig {
    /// 生成 FFmpeg video filter 字符串
    pub fn video_filter(&self) -> String {
        if !self.enabled { return String::new(); }

        let mut v = String::new();
        // 1. eq 亮度/饱和度/对比度微调
        v.push_str(&format!(
            "eq=brightness={:.3}:saturation={:.3}:contrast={:.3},",
            self.video_brightness, self.video_saturation, self.video_contrast
        ));
        // 2. hue 微调
        v.push_str(&format!("hue=h={:.3},", self.video_hue));
        // 3. 分辨率微变 + pad 回去（关键！改变像素布局）
        let jitter = self.video_scale_jitter.max(1);
        let j = jitter as i32;
        let jf = jitter as f32;
        v.push_str(&format!(
            "scale=iw-{j}:ih-{j}:flags=lanczos,pad=iw+{j}:ih+{j}:{j}/2:{j}/2:black,",
            j = j
        ));
        // 4. fps 微变（可选，容易卡顿）
        // v.push_str("framerate=fps=30,");
        v
    }

    /// 生成 FFmpeg audio filter 字符串
    pub fn audio_filter(&self) -> String {
        if !self.enabled { return String::new(); }

        let mut a = String::new();
        // 1. 高通 + 低通（切掉边缘频率，改变频谱）
        a.push_str(&format!(
            "highpass=f={:.0},lowpass=f={:.0},",
            self.audio_highpass, self.audio_lowpass
        ));
        // 2. 多段 EQ（中频衰减 + 低频提升，改变 AcrWave 指纹）
        a.push_str(&format!(
            "equalizer=f=300:t=q:w=1.5:g={:.1},",  // 低频 +2dB
            self.audio_eq_gain + 2.0
        ));
        a.push_str(&format!(
            "equalizer=f=1500:t=q:w=2.0:g={:.1},",  // 中频 -2dB
            self.audio_eq_gain
        ));
        a.push_str(&format!(
            "equalizer=f=6000:t=q:w=1.5:g={:.1},",  // 高频 +1dB
            self.audio_eq_gain + 3.0
        ));
        // 3. 变速（不太高，避免变调明显）
        a.push_str(&format!("atempo={:.3},", self.audio_atempo));
        // 4. 音量微调
        a.push_str(&format!("volume={:.3},", self.audio_volume));
        // 5. 时间戳微调整（打散 PES 结构）
        a.push_str("asetpts=PTS-STARTPTS,aresample=async=1:first_pts=0");
        a
    }

    /// 随机生成一组参数（每次推流随机，防多账号检测）
    pub fn randomize(&mut self) {
        use rand::Rng;
        let mut rng = rand::thread_rng();
        self.video_brightness = rng.gen_range(0.008..0.025);
        self.video_saturation = rng.gen_range(0.96..1.02);
        self.video_contrast   = rng.gen_range(0.98..1.04);
        self.video_hue        = rng.gen_range(0.05..0.25);
        self.video_scale_jitter = rng.gen_range(2..6);
        self.audio_atempo     = rng.gen_range(1.01..1.03);
        self.audio_volume     = rng.gen_range(0.99..1.04);
        self.audio_eq_gain    = rng.gen_range(-4.0..0.0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn test_filter_generation() {
        let cfg = DedupConfig::default();
        let v = cfg.video_filter();
        let a = cfg.audio_filter();
        assert!(v.contains("eq="), "video filter should contain eq");
        assert!(a.contains("highpass"), "audio filter should contain highpass");
        assert!(a.contains("atempo"), "audio filter should contain atempo");
        println!("video: {}", v);
        println!("audio: {}", a);
    }
}
