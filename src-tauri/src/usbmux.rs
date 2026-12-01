//! usbmuxd client - Apple USB multiplex protocol.
//! Allows TCP connections over USB to iPhone apps (e.g., VCam at port 38471).
//!
//! Protocol (matching 四海 usbmux-client.js + libimobiledevice):
//!   Header: 16 bytes LITTLE-ENDIAN
//!     [0..3]   total packet length (header + body)
//!     [4..7]   version (= 1 = plist)
//!     [8..11]  message type (= 8 = plist)
//!     [12..15] tag (incrementing, matches response)
//!   Body: XML plist
//!
//! Ref: D:\temp_sihai_app\resources\usb-selftest\usbmux-client.js

use serde::{Deserialize, Serialize};
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::Duration;

use crate::config::USBMUX_PORT;
use crate::error::{QuantumError, QuantumResult};

const USBMUX_HEADER_BYTES: usize = 16;
const USBMUX_VERSION_PLIST: u32 = 1;
const USBMUX_MESSAGE_PLIST: u32 = 8;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UsbDevice {
    pub device_id: u32,
    pub serial_number: String,
    pub product_id: u16,
    pub vendor_id: u16,
    pub location_id: u32,
    pub connection_type: String,
}

#[derive(Debug)]
pub struct UsbMuxConnection {
    pub device_id: u32,
    pub stream: TcpStream,
}

impl UsbMuxConnection {
    /// Connect to usbmuxd and ask to tunnel to `port` on the iPhone
    pub fn connect(device_id: u32, port: u16, timeout_ms: u64) -> QuantumResult<Self> {
        let addr: SocketAddr = format!("127.0.0.1:{}", USBMUX_PORT).parse()
            .map_err(|e| QuantumError::UsbMuxError(format!("invalid addr: {}", e)))?;

        let mut stream = TcpStream::connect_timeout(&addr, Duration::from_millis(timeout_ms))
            .map_err(|e| QuantumError::UsbMuxError(format!("connect usbmuxd: {}", e)))?;

        let port_net = port_to_network(port);
        let request = encode_plist(&[
            ("MessageType", "Connect"),
            ("BundleID", "com.quantum.tech"),
            ("ClientVersionString", "Quantum Tech USB Direct 1.0"),
            ("ProgName", "QuantumTech"),
            ("kLibUSBMuxVersion", "3"),
        ])?;

        send_mux_packet(&mut stream, &request, 1)?;
        let response = read_mux_packet(&mut stream, 1)?;

        // Response is a plist dict with key "Number" (integer result code)
        let result = extract_plist_int(&response, "Number")
            .ok_or_else(|| QuantumError::UsbMuxError("no Number in Connect response".into()))?;

        if result != 0 {
            return Err(QuantumError::UsbMuxError(format!(
                "Connect failed: Number={} (3=iPhone not in VCam mode)", result
            )));
        }

        stream.set_nodelay(true).ok();
        Ok(Self { device_id, stream })
    }

    pub fn stream(&mut self) -> &mut TcpStream {
        &mut self.stream
    }
}

/// Port number → usbmuxd network byte order (big-endian u16 as integer value)
fn port_to_network(port: u16) -> u16 {
    // usbmuxd expects port encoded as network-byte-order integer
    ((port & 0xff) << 8) | ((port >> 8) & 0xff)
}

/// List all connected devices via usbmuxd ListDevices
pub fn list_devices(timeout_ms: u64) -> QuantumResult<Vec<UsbDevice>> {
    let addr: SocketAddr = format!("127.0.0.1:{}", USBMUX_PORT).parse().unwrap();
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_millis(timeout_ms))
        .map_err(|e| QuantumError::UsbMuxError(format!("connect usbmuxd: {}", e)))?;

    let request = encode_plist(&[
        ("MessageType", "ListDevices"),
        ("BundleID", "com.quantum.tech"),
        ("ClientVersionString", "Quantum Tech USB Direct 1.0"),
        ("ProgName", "QuantumTech"),
        ("kLibUSBMuxVersion", "3"),
    ])?;

    send_mux_packet(&mut stream, &request, 1)?;
    let response = read_mux_packet(&mut stream, 1)?;

    // Response plist has DeviceList array on success
    let devices = extract_device_list(&response);
    Ok(devices)
}

// ============ Protocol helpers ============

/// Build XML plist dict from string key/value pairs
fn encode_plist(entries: &[(&str, &str)]) -> QuantumResult<Vec<u8>> {
    let mut xml = String::from(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
        <!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n\
        <plist version=\"1.0\">\n<dict>\n"
    );
    for (k, v) in entries {
        // Escape special chars
        let key = escape_xml(k);
        let val = escape_xml(v);
        // Integer values (DeviceID, PortNumber, Number) need <integer> tag
        let is_integer = matches!(*k, "DeviceID" | "PortNumber" | "kLibUSBMuxVersion" | "Number" | "Result");
        if is_integer && v.parse::<i64>().is_ok() {
            xml.push_str(&format!("  <key>{}</key><integer>{}</integer>\n", escape_xml(k), escape_xml(v)));
        } else {
            xml.push_str(&format!("  <key>{}</key><string>{}</string>\n", key, val));
        }
    }
    xml.push_str("</dict>\n</plist>\n");
    Ok(xml.into_bytes())
}

fn escape_xml(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
        .replace('"', "&quot;").replace('\'', "&apos;")
}

/// Send mux packet: 16-byte LE header + plist body
fn send_mux_packet(stream: &mut TcpStream, plist: &[u8], tag: u32) -> QuantumResult<()> {
    let total_len = (USBMUX_HEADER_BYTES + plist.len()) as u32;
    let mut header = [0u8; USBMUX_HEADER_BYTES];
    header[0..4].copy_from_slice(&total_len.to_le_bytes());
    header[4..8].copy_from_slice(&USBMUX_VERSION_PLIST.to_le_bytes());
    header[8..12].copy_from_slice(&USBMUX_MESSAGE_PLIST.to_le_bytes());
    header[12..16].copy_from_slice(&tag.to_le_bytes());

    stream.write_all(&header)?;
    stream.write_all(plist)?;
    stream.flush()?;
    Ok(())
}

/// Read mux packet, validate header, return body (XML plist bytes)
fn read_mux_packet(stream: &mut TcpStream, expected_tag: u32) -> QuantumResult<Vec<u8>> {
    let mut header = [0u8; USBMUX_HEADER_BYTES];
    stream.read_exact(&mut header).map_err(|e| {
        QuantumError::UsbMuxError(format!("read usbmux header: {}", e))
    })?;

    let total_len = u32::from_le_bytes(header[0..4].try_into().unwrap()) as usize;
    let version = u32::from_le_bytes(header[4..8].try_into().unwrap());
    let msg_type = u32::from_le_bytes(header[8..12].try_into().unwrap());
    let tag = u32::from_le_bytes(header[12..16].try_into().unwrap());

    if version != USBMUX_VERSION_PLIST || msg_type != USBMUX_MESSAGE_PLIST {
        return Err(QuantumError::UsbMuxError(format!(
            "bad usbmux response: version={} msg={}", version, msg_type
        )));
    }
    if tag != expected_tag {
        return Err(QuantumError::UsbMuxError(format!(
            "tag mismatch: expected {} got {}", expected_tag, tag
        )));
    }
    if total_len < USBMUX_HEADER_BYTES {
        return Err(QuantumError::UsbMuxError("packet too short".into()));
    }

    let body_len = total_len - USBMUX_HEADER_BYTES;
    let mut body = vec![0u8; body_len];
    stream.read_exact(&mut body).map_err(|e| {
        QuantumError::UsbMuxError(format!("read usbmux body: {}", e))
    })?;
    Ok(body)
}

/// Extract <integer> value for a key from XML plist body
fn extract_plist_int(data: &[u8], key: &str) -> Option<i64> {
    let text = String::from_utf8_lossy(data);
    let needle = format!("<key>{}</key>", key);
    let pos = text.find(&needle)?;
    let rest = &text[pos..];

    if let Some(m) = rest.find("<integer>") {
        let after = &rest[m + "<integer>".len()..];
        let end = after.find("</integer>").unwrap_or(after.len());
        after[..end].trim().parse::<i64>().ok()
    } else if let Some(m) = rest.find("<string>") {
        let after = &rest[m + "<string>".len()..];
        let end = after.find("</string>").unwrap_or(after.len());
        after[..end].trim().parse::<i64>().ok()
    } else {
        None
    }
}

/// Extract DeviceList from ListDevices response plist
fn extract_device_list(data: &[u8]) -> Vec<UsbDevice> {
    let text = String::from_utf8_lossy(data);
    let mut devices = Vec::new();

    // Find DeviceList <array> content boundaries using <array>...</array>
    let array_start = match text.find("<key>DeviceList</key>") {
        Some(p) => p,
        None => return devices,
    };
    let after_key = &text[array_start..];
    let arr_tag = match after_key.find("<array>") {
        Some(p) => array_start + p,
        None => return devices,
    };

    // Find matching </array> using depth
    let mut depth = 0i32;
    let mut arr_content_start = 0usize;
    let mut arr_content_end = text.len();
    let mut i = arr_tag;
    while i < text.len() {
        if text[i..].starts_with("<array>") {
            if depth == 0 { arr_content_start = i + 7; }
            depth += 1;
            i += 7;
        } else if text[i..].starts_with("</array>") {
            depth -= 1;
            if depth == 0 {
                arr_content_end = i;
                break;
            }
            i += 8;
        } else {
            i += 1;
        }
    }
    let arr_content = &text[arr_content_start..arr_content_end];

    // Extract each top-level <dict>...</dict> from the array (ignore nested dicts like Properties)
    let mut depth = 0i32;
    let mut dict_start = 0usize;
    let mut j = 0;
    let chars: Vec<char> = arr_content.chars().collect();
    while j < chars.len() {
        let remaining: String = chars[j..].iter().collect();
        if remaining.starts_with("<dict>") {
            if depth == 0 { dict_start = j; }
            depth += 1;
            j += 6;
        } else if remaining.starts_with("</dict>") {
            depth -= 1;
            if depth == 0 {
                let dict_block: String = chars[dict_start..=j + 6].iter().collect();
                // Parse fields from this dict (searches nested Properties too)
                let device_id = extract_plist_int(dict_block.as_bytes(), "DeviceID");
                let serial = extract_plist_string(dict_block.as_bytes(), "SerialNumber");
                let conn_type = extract_plist_string(dict_block.as_bytes(), "ConnectionType");
                let product_id = extract_plist_int(dict_block.as_bytes(), "ProductID");
                let vendor_id = extract_plist_int(dict_block.as_bytes(), "VendorID");
                let location_id = extract_plist_int(dict_block.as_bytes(), "LocationID");

                if let Some(id) = device_id {
                    devices.push(UsbDevice {
                        device_id: id as u32,
                        serial_number: serial.unwrap_or_default(),
                        product_id: product_id.unwrap_or(0) as u16,
                        vendor_id: vendor_id.unwrap_or(0) as u16,
                        location_id: location_id.unwrap_or(0) as u32,
                        connection_type: conn_type.unwrap_or_else(|| "USB".into()),
                    });
                }
                j += 7;
            } else {
                j += 7;
            }
        } else {
            j += 1;
        }
    }
    devices
}

fn extract_plist_string(data: &[u8], key: &str) -> Option<String> {
    let text = String::from_utf8_lossy(data);
    let needle = format!("<key>{}</key>", key);
    let pos = text.find(&needle)?;
    let rest = &text[pos..];

    if let Some(m) = rest.find("<string>") {
        let after = &rest[m + "<string>".len()..];
        let end = after.find("</string>").unwrap_or(after.len());
        return Some(after[..end].to_string());
    }
    None
}
