"""完整 parse crash v24"""
import json

text = open(r'D:\quantum-tech\crash_v24_new.ips', 'r', encoding='utf-8').read()
first_brace = text.index('{')
second_brace = text.index('{', first_brace + 1)
depth = 0
end = -1
started = False
for i in range(second_brace, len(text)):
    c = text[i]
    if c == '{':
        depth += 1
        started = True
    elif c == '}':
        depth -= 1
        if started and depth == 0:
            end = i + 1
            break
data = json.loads(text[second_brace:end])

# 所有 threads 摘要
threads = data.get('threads', [])
print(f'总 threads: {len(threads)}')
for t in threads:
    tid = t['id']
    name = t.get('name', '')
    crashed = t.get('crashed', False)
    bt = t.get('backtrace', [])
    print(f'\nThread #{tid} crashed={crashed} name={name} frames={len(bt)}')
    for i, f in enumerate(bt[:10]):
        print(f'  {i}: {f}')
    if len(bt) > 10:
        print(f'  ... +{len(bt)-10} more')

print('\n\n=== ASI (abort message) ===')
print(data.get('exception', {}).get('ASI', 'NONE')[:500])
print()
print('=== Exception ===')
exc = data.get('exception', {})
for k, v in exc.items():
    print(f'  {k}: {v}')

# watchdog 的关键：哪个 thread 在等什么
print('\n\n=== 搜 wait / lock / semaphore / dispatch ===')
for t in threads:
    bt = t.get('backtrace', [])
    for f in bt:
        if any(k in f.lower() for k in ['wait', 'lock', 'semaphore', 'dispatch', 'runtime', 'objc', 'dlopen', 'dlsym', 'pthread']):
            print(f'  Thread #{t["id"]}: {f}')
