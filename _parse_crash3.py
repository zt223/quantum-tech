import json

with open('output/crashes/Aweme-2026-12-02-110145.ips', 'r', encoding='utf-8') as f:
    content = f.read()

start = content.find('{', 1)
end = content.rfind('}') + 1
json_str = content[start:end]
data = json.loads(json_str)

# Thread 0 frames 用的是 frames[] 不是 backtrace.content[]
t0 = data['threads'][0]
frames = t0.get('frames', [])

# images 用来 resolve imageName
images = data.get('images', [])

print('=== Thread 0 (主线程) 完整崩溃堆栈 ===')
print(f'pc=0x{t0["threadState"]["pc"]["value"]:x}  queue={t0.get("queue","?")}')
print()

# 打印 image 里的 VCam 镜像
vcam_img_idx = None
for idx, img in enumerate(images):
    name = img.get('name', '')
    if 'VCam' in name or 'LocalVideo' in name:
        print(f'Image[{idx}]: {name}  base=0x{img.get("base",0):x}  uuid={img.get("uuid","")}')
        vcam_img_idx = idx

print()

for j, frame in enumerate(frames):
    img_idx = frame.get('imageIndex', -1)
    img_name = images[img_idx]['name'] if 0 <= img_idx < len(images) else '?'
    sym = frame.get('symbol', '?')
    sym_off = frame.get('symbolOffset', '')
    img_off = frame.get('imageOffset', 0)
    pc = frame.get('instructionAddr', '')
    
    marker = ''
    if j == 0:
        marker = '  <<< CRASH HERE'
    if 'objc' in img_name.lower() or 'runtime' in str(sym).lower():
        marker += '  [OBJCRUNTIME]'
    if img_idx == vcam_img_idx:
        marker += '  <<< VCam!!'
    
    print(f'  {j:3d}  [{img_idx:2d}] {img_name:35s}  {sym}+{sym_off}{marker}')

# 看 faulting thread pc 对应的 frame
pc_val = t0['threadState']['pc']['value']
print(f'\n=== PC=0x{pc_val:x} 对应的 frame ===')
for j, frame in enumerate(frames):
    img_idx = frame.get('imageIndex', -1)
    img = images[img_idx] if 0 <= img_idx < len(images) else {}
    base = img.get('base', 0)
    img_off = frame.get('imageOffset', 0)
    abs_addr = base + img_off
    print(f'  Frame {j}: image={img.get("name","?")} base=0x{base:x} offset=0x{img_off:x} abs=0x{abs_addr:x}')
    if abs_addr <= pc_val < abs_addr + 0x100:
        print(f'  *** MATCH! Thread 0 在这个 frame 里死锁了！***')
