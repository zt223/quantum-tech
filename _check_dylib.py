import re

data = open(r'D:\quantum-tech\ios-dylib\artifacts_v14\VCamLocalVideoV2_13_stream_base.dylib', 'rb').read()

# 搜所有可打印字符串
strings = re.findall(rb'[\x20-\x7e]{2,}', data)

# 搜 constructor 日志
print('=== constructor 日志 ===')
for s in strings:
    if b'=====' in s or b'lzkj_dylib' in s.lower() or b'v14' in s.lower() or b'hook_install' in s.lower():
        try:
            print(f'  {s.decode("ascii", errors="replace")}')
        except:
            pass

print('\n=== 搜 bridge 里的关键字 ===')
for kw in [b'LoadMarker', b'usb_direct started', b'USB \xe7\x9b\xb4\xe8\xbf\x9e', b'\xe7\x9b\xb4\xe8\xbf\x9e', b'\xe9\x87\x8f\xe5\xad\x90']:
    matches = [s for s in strings if kw.lower() in s.lower()]
    for m in matches[:5]:
        print(f'  {m}')

# 搜 ObjC class 引用（找 forwardingTargetForSelector 有没有被用到）
print('\n=== ObjC runtime API ===')
for s in strings:
    if b'objc_' in s or b'class_add' in s or b'method_' in s:
        try:
            print(f'  {s.decode("ascii", errors="replace")}')
        except:
            pass
