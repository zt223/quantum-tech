//! Machine authentication and hardware fingerprint.
//! Mirrors 四海 auth-session.js + get-system-profile.
//!
//! Uses SHA256 over MachineGuid + hostname to create a stable machine hash.
//! Card verification protocol placeholders (真实 API 调用需要后端).

use chrono::{Datelike, Local};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::process::Command;

use crate::error::{QuantumError, QuantumResult};

/// Get Windows MachineGuid from registry
pub fn query_machine_guid() -> QuantumResult<String> {
    let output = Command::new("reg")
        .args(["query", "HKLM\\SOFTWARE\\Microsoft\\Cryptography", "/v", "MachineGuid", "/reg:64"])
        .output()
        .map_err(|e| QuantumError::AuthError(format!("reg query: {}", e)))?;

    if !output.status.success() {
        return Err(QuantumError::AuthError("reg query failed".into()));
    }

    let stdout = String::from_utf8_lossy(&output.stdout);
    // Parse: "    MachineGuid    REG_SZ    xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
    for line in stdout.lines() {
        if line.contains("MachineGuid") {
            let parts: Vec<&str> = line.split_whitespace().collect();
            if parts.len() >= 4 {
                return Ok(parts[parts.len() - 1].to_string());
            }
        }
    }

    Err(QuantumError::AuthError("MachineGuid not found".into()))
}

/// Get stable machine hash (SHA256 of guid + hostname)
pub fn machine_hash() -> QuantumResult<String> {
    let guid = query_machine_guid().unwrap_or_else(|_| "unknown-guid".into());
    let hostname = hostname();

    let mut hasher = Sha256::new();
    hasher.update(b"quantum-tech-machine-hash-v1:");
    hasher.update(guid.as_bytes());
    hasher.update(b"|");
    hasher.update(hostname.as_bytes());

    Ok(hex::encode(hasher.finalize()))
}

pub fn hostname() -> String {
    std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .unwrap_or_else(|_| "unknown".into())
}

/// System profile for health checks (CPU, RAM, GPU, OS)
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct SystemProfile {
    pub cpu_name: String,
    pub cpu_cores: u32,
    pub total_memory_mb: u64,
    pub gpu_name: String,
    pub gpu_memory_mb: u64,
    pub os_version: String,
    pub hostname: String,
}

pub fn system_profile() -> QuantumResult<SystemProfile> {
    let mut profile = SystemProfile {
        hostname: hostname(),
        ..Default::default()
    };

    // OS version (Windows)
    if let Ok(out) = Command::new("cmd").args(["/c", "ver"]).output() {
        profile.os_version = String::from_utf8_lossy(&out.stdout).trim().to_string();
    }

    // CPU + memory via wmic
    if let Ok(out) = Command::new("wmic")
        .args(["cpu", "get", "Name,NumberOfCores", "/value"])
        .output()
    {
        let text = String::from_utf8_lossy(&out.stdout);
        for line in text.lines() {
            if line.starts_with("Name=") {
                profile.cpu_name = line["Name=".len()..].trim().to_string();
            } else if line.starts_with("NumberOfCores=") {
                if let Ok(v) = line["NumberOfCores=".len()..].trim().parse::<u32>() {
                    profile.cpu_cores = v;
                }
            }
        }
    }

    if let Ok(out) = Command::new("wmic")
        .args(["computersystem", "get", "TotalPhysicalMemory", "/value"])
        .output()
    {
        let text = String::from_utf8_lossy(&out.stdout);
        for line in text.lines() {
            if line.starts_with("TotalPhysicalMemory=") {
                if let Ok(bytes) = line["TotalPhysicalMemory=".len()..].trim().parse::<u64>() {
                    profile.total_memory_mb = bytes / (1024 * 1024);
                }
            }
        }
    }

    // GPU via nvidia-smi (best effort, not all machines have NVIDIA)
    if let Ok(out) = Command::new("nvidia-smi")
        .args(["--query-gpu=name,memory.total", "--format=csv,noheader,nounits"])
        .output()
    {
        let text = String::from_utf8_lossy(&out.stdout).trim().to_string();
        let parts: Vec<&str> = text.split(',').collect();
        if parts.len() >= 2 {
            profile.gpu_name = parts[0].trim().to_string();
            if let Ok(m) = parts[1].trim().parse::<u64>() {
                profile.gpu_memory_mb = m;
            }
        }
    }

    Ok(profile)
}

/// Simple license days check (placeholder — real impl hits API)
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct LicenseStatus {
    pub days_remaining: i64,
    pub active: bool,
    pub plan: String,
    pub last_checked: String,
}

pub fn check_license_days() -> LicenseStatus {
    // For now: allow 30 days grace for beta testing
    let now = Local::now();
    LicenseStatus {
        days_remaining: 30,
        active: true,
        plan: "beta".into(),
        last_checked: now.to_rfc3339(),
    }
}
