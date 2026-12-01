import av, socket, struct, time, sys
from fractions import Fraction

# 1) 编码 H.264 (Annex-B)
codec = av.CodecContext.create('h264', 'w')
codec.width = 640
codec.height = 480
codec.pix_fmt = 'yuv420p'
codec.time_base = Fraction(1, 30)
codec.bit_rate = 800000
codec.gop_size = 30
codec.open()

def make_frame(pts, yval):
    f = av.VideoFrame(640, 480, 'yuv420p')
    f.pts = pts
    f.planes[0].update(bytes([yval]) * (640 * 480))
    f.planes[1].update(bytes([128]) * (320 * 240))
    f.planes[2].update(bytes([128]) * (320 * 240))
    return f

packets = []
for i in range(15):
    yval = 60 + i * 12
    for p in codec.encode(make_frame(i, yval)):
        packets.append(p)
for p in codec.encode(None):
    packets.append(p)

print('packets:', len(packets))
aus = []
for p in packets:
    d = bytes(p)
    if len(d) < 5:
        continue
    # 检测 Annex-B start code 与 NAL 类型
    if d[:4] == b'\x00\x00\x00\x01':
        ntype = d[4] & 0x1f
    elif d[:3] == b'\x00\x00\x01':
        ntype = d[3] & 0x1f
    else:
        ntype = d[0] & 0x1f
    aus.append((d, bool(p.is_keyframe), ntype))
    print('  AU %2d: %5d bytes, keyframe=%s, firstNAL=%d' % (len(aus) - 1, len(d), p.is_keyframe, ntype))

if not aus:
    print('NO PACKETS')
    sys.exit(1)

# 2) 发送
s = socket.socket()
s.settimeout(5)
s.connect(('127.0.0.1', 38471))
print('已连接，发送 HELLO')
payload = b'{"Hello":true,"version":1}'
hello = (b'HJUD' + bytes([1]) + bytes([1]) + struct.pack('>H', 0)
         + struct.pack('>I', 0x12345678) + struct.pack('>I', 0)
         + struct.pack('>Q', 0) + struct.pack('>I', len(payload)) + struct.pack('>I', 0)
         + payload)
s.sendall(hello)

seq = 1
for d, is_key, ntype in aus:
    flags = 0x0001 if is_key else 0
    hdr = (b'HJUD' + bytes([1]) + bytes([16]) + struct.pack('>H', flags)
           + struct.pack('>I', 0x12345678) + struct.pack('>I', seq)
           + struct.pack('>Q', seq * 33333) + struct.pack('>I', len(d)) + struct.pack('>I', 0))
    s.sendall(hdr + d)
    seq += 1
print('已发送 %d 个 VIDEO 帧' % len(aus))
time.sleep(2)
s.close()
print('完成')
