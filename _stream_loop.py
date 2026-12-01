import av, socket, struct, time, sys
from fractions import Fraction

# 编码一段循环视频 (640x480)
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
for i in range(30):
    yval = 80 + (i % 15) * 10
    for p in codec.encode(make_frame(i, yval)):
        packets.append(p)
for p in codec.encode(None):
    packets.append(p)

aus = [(bytes(p), bool(p.is_keyframe)) for p in packets if len(bytes(p)) >= 5]
print('循环 AU 数:', len(aus), '关键帧数:', sum(1 for _, k in aus if k), flush=True)

seq = 1
while True:
    try:
        s = socket.socket()
        s.settimeout(5)
        s.connect(('127.0.0.1', 38471))
        payload = b'{"Hello":true,"version":1}'
        hello = (b'HJUD' + bytes([1]) + bytes([1]) + struct.pack('>H', 0)
                 + struct.pack('>I', 0x12345678) + struct.pack('>I', 0)
                 + struct.pack('>Q', 0) + struct.pack('>I', len(payload)) + struct.pack('>I', 0)
                 + payload)
        s.sendall(hello)
        print('已连接，开始推流...', flush=True)
        while True:
            for d, is_key in aus:
                flags = 0x0001 if is_key else 0
                hdr = (b'HJUD' + bytes([1]) + bytes([16]) + struct.pack('>H', flags)
                       + struct.pack('>I', 0x12345678) + struct.pack('>I', seq)
                       + struct.pack('>Q', seq * 33333) + struct.pack('>I', len(d)) + struct.pack('>I', 0))
                s.sendall(hdr + d)
                seq += 1
                time.sleep(0.033)
    except Exception as e:
        print('连接中断，3 秒后重连:', e, flush=True)
        time.sleep(3)
