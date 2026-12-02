import json, re

with open('output/crashes/Aweme-2026-12-02-110145.ips', 'r', encoding='utf-8') as f:
    content = f.read()

# ips 格式：第一行是 app info，然后是一个 JSON blob（可能有换行）
# 找第一个 { 到最后一个 }
start = content.find('{', 1)
end = content.rfind('}') + 1
json_str = content[start:end]

data = json.loads(json_str)

print('=== Exception ===')
print(json.dumps(data.get('exception', {}), indent=2, ensure_ascii=False))
print()
print('=== Termination Reason ===')
print(json.dumps(data.get('termination', {}), indent=2, ensure_ascii=False))
print()
print('=== ASI ===')
print(json.dumps(data.get('asi', {}), indent=2, ensure_ascii=False))
print()
print(f'=== Faulting Thread: {data.get("faultingThread")} ===')
print()

threads = data.get('threads', [])
print(f'总线程数: {len(threads)}')

for i, t in enumerate(threads):
    name = t.get('name', '(unnamed)')
    is_fault = (i == data.get('faultingThread', -1))
    is_main = ('main' in str(name).lower())
    if is_fault or is_main or i < 5:
        tag = '  *** FAULTING ***' if is_fault else ('  [MAIN]' if is_main else '')
        print(f'\n--- Thread {i}: {name}{tag} ---')
        bt = t.get('backtrace', {})
        frames = bt.get('content', [])
        for j, frame in enumerate(frames[:40]):
            img = frame.get('imageName', '?')
            sym = frame.get('symbol', '?')
            sym_off = frame.get('symbolOffset', '')
            addr = frame.get('instructionAddr', '')
            marker = '  <<< LZKJ' if 'VCam' in img or 'lzkj' in str(sym).lower() else ''
            print(f'  {j:3d}  {img:35s}  {sym}+0x{sym_off:x}{marker}')

print('\n=== 包含 VCam 的二进制镜像 ===')
for img in data.get('images', []):
    name = img.get('name', '')
    if 'VCam' in name or 'lzkj' in name.lower():
        print(f"  {name}  base=0x{img.get('base',0):x}  size={img.get('size',0)}")
