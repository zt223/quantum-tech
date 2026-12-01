"""
推流真实视频到 iPhone（HJUD v1 协议 over USB）

用法：_stream_real.py  [视频路径] [起始时间秒]
默认视频：D:\zbsc\小土豆 恩施小土豆 8.16\9月25日定稿.mp4
默认从头开始

编码参数：640x480 / H.264 Baseline / 30fps / ~800kbps / Annex-B
"""
import av, socket, struct, time, sys
from fractions import Fraction

VIDEO = r"D:\zbsc\小土豆 恩施小土豆 8.16\9月25日定稿.mp4"
if len(sys.argv) > 1:
    VIDEO = sys.argv[1]
START_SEC = float(sys.argv[2]) if len(sys.argv) > 2 else 0.0

print(f"打开视频: {VIDEO}", flush=True)
container = av.open(VIDEO)
stream = container.streams.video[0]
print(f"原视频: {stream.width}x{stream.height}, {float(stream.average_rate):.1f}fps", flush=True)

# ========== 编码参数（和 dylib VT decoder 对齐） ==========
ENC_W = 640
ENC_H = 480
FPS = 30

codec = av.CodecContext.create('h264', 'w')
codec.width = ENC_W
codec.height = ENC_H
codec.pix_fmt = 'yuv420p'
codec.time_base = Fraction(1, FPS)
codec.bit_rate = 800000
codec.gop_size = FPS        # 每秒一个 keyframe
codec.profile = 'baseline'  # Baseline profile 兼容性最好
codec.level = 3.0
codec.open()

# 如果不是 baseline，则降级（有些 PyAV 版本没 profile 属性）
try:
    codec.profile = 'baseline'
except:
    pass

# 跳到指定时间
if START_SEC > 0:
    container.seek(int(START_SEC * stream.time_base.denominator / stream.time_base.numerator),
                   stream=stream)

seq = 1
frame_count = 0

while True:
    try:
        s = socket.socket()
        s.settimeout(8)
        s.connect(('127.0.0.1', 38471))
        print(f"\n✅ 已连接 iPhone，开始推真实视频帧 ({ENC_W}x{ENC_H}, {FPS}fps)...", flush=True)

        for frame in container.decode(video=0):
            # 缩放到 640x480
            if frame.width != ENC_W or frame.height != ENC_H:
                frame = frame.reformat(width=ENC_W, height=ENC_H, format='yuv420p')
            else:
                frame = frame.reformat(format='yuv420p')

            # 编码
            for pkt in codec.encode(frame):
                au = bytes(pkt)
                if len(au) < 8:
                    continue

                is_key = pkt.is_keyframe
                flags = 0x0001 if is_key else 0

                # HJUD v1 header
                hdr = (b'HJUD' + bytes([1]) + bytes([16]) + struct.pack('>H', flags)
                       + struct.pack('>I', 0) + struct.pack('>I', seq)
                       + struct.pack('>Q', seq * 33333) + struct.pack('>I', len(au)) + struct.pack('>I', 0))
                try:
                    s.sendall(hdr + au)
                except (BrokenPipeError, OSError):
                    raise

                seq += 1
                frame_count += 1
                if frame_count % 150 == 0:
                    print(f"  已发送 {frame_count} 帧, AU={len(au)}B", flush=True)

            # 控制帧率
            time.sleep(1.0 / FPS)

        # 视频播完了，循环
        print("🔁 视频播完，从头再来...", flush=True)
        container.seek(0)
        frame_count = 0

    except BrokenPipeError:
        print("连接断开（对方关闭），重连中...", flush=True)
        try: s.close()
        except: pass
        time.sleep(2)
    except Exception as e:
        print(f"连接异常: {e}，3秒后重连...", flush=True)
        try: s.close()
        except: pass
        time.sleep(3)
