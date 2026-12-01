//
//  substrate.h  — 最小 stub，只声明我们用到的函数
//  免卡 IPA 里已经带了真正的 libsubstrate.dylib，编译时只需要头文件
//

#ifndef SUBSTRATE_H
#define SUBSTRATE_H

#include <objc/objc.h>

#ifdef __cplusplus
extern "C" {
#endif

// 替换 Objective-C 方法的实现
BOOL MSHookMessageEx(Class _class, SEL _cmd, IMP newImp, IMP *oldImp);

// 替换 C 函数（GOT hook）
BOOL MSHookFunction(void *symbol, void *replacement, void **old);

// 获取 image 基地址（dyld_get_image）
void *MSGetImageByName(const char *name);
void *MSFindSymbol(void *image, const char *name);

#ifdef __cplusplus
}
#endif

#endif // SUBSTRATE_H
