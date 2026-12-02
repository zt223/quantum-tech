import json, re

with open('output/crashes/Aweme-2026-12-02-110145.ips', 'r', encoding='utf-8') as f:
    content = f.read()

start = content.find('{', 1)
end = content.rfind('}') + 1
json_str = content[start:end]

data = json.loads(json_str)

threads = data.get('threads', [])
print(f'总线程数: {len(threads)}')

# 打印 Thread 0 完整结构
print('\n=== Thread 0 (FAULTING) 完整结构 keys ===')
t0 = threads[0]
for k in t0.keys():
    v = t0[k]
    if isinstance(v, list) and len(v) > 5:
        print(f'  {k}: list[{len(v)}] first={v[0] if v else "empty"}')
    else:
        print(f'  {k}: {v}')

# 搜索 VCam 出现在哪个线程
print('\n=== 所有线程中搜索 VCam ===')
for i, t in enumerate(threads):
    bt = t.get('backtrace', {})
    frames = bt.get('content', [])
    for j, frame in enumerate(frames):
        img = frame.get('imageName', '')
        if 'VCam' in img or 'lzkj' in str(img).lower():
            sym = frame.get('symbol', '?')
            print(f'  Thread {i} frame {j}: {img}! {sym}')

# 搜索所有主线程 / unnamed 但 CPU 时间高
print('\n=== Thread 0 详细 backtrace ===')
t0 = threads[0]
bt = t0.get('backtrace', {})
print(f'backtrace keys: {list(bt.keys())}')
content_frames = bt.get('content', [])
print(f'frames count: {len(content_frames)}')
for j, frame in enumerate(content_frames[:50]):
    print(f'  {j}: {frame}')

# 看 images 里 VCam 的 UUID（确认加载了）
print('\n=== 搜索 VCamLocalVideo 镜像 ===')
for img in data.get('images', []):
    name = img.get('name', '')
    uuid = img.get('uuid', '')
    if 'VCam' in name or 'LocalVideo' in name:
        print(f'  {name}  uuid={uuid}  base=0x{img.get("base",0):x}  size={img.get("size",0)}')
