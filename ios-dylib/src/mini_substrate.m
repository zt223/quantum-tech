/*
 * mini_substrate.c — 只实现我们需要的 MSHookMessageEx
 *
 * 参考 Substrate / libhooker 开源实现
 * 核心逻辑：替换 ObjC 方法的 IMP，并遍历所有子类一起替换
 */

#include <objc/runtime.h>
#include <stdlib.h>
#include "substrate.h"

struct MSHookEntry {
    Class cls;
    SEL sel;
    IMP newImp;
    IMP oldImp;
    struct MSHookEntry *next;
};

static struct MSHookEntry *g_hooks = NULL;

/* 核心：遍历 cls 的所有子类，替换它们的 sel 方法的 IMP */
static void hook_class_tree(Class cls, SEL sel, IMP newImp, IMP *oldStored) {
    Method m = class_getInstanceMethod(cls, sel);
    if (m) {
        IMP orig = method_getImplementation(m);
        if (oldStored && !*oldStored) {
            *oldStored = orig;  /* 基类的原始 IMP 存下来 */
        }
        IMP old = method_setImplementation(m, newImp);
        (void)old; /* 返回的是之前的 IMP，可能和 orig 一样（第一次换）*/
    }

    /* 递归子类 */
    int classCount = objc_getClassList(NULL, 0);
    Class *allClasses = (Class *)malloc(sizeof(Class) * classCount);
    classCount = objc_getClassList(allClasses, classCount);

    for (int i = 0; i < classCount; i++) {
        Class sub = allClasses[i];
        /* 遍历父类链判断是不是子类 */
        Class cur = sub;
        BOOL isSub = NO;
        while (cur) {
            if (cur == cls) { isSub = (sub != cls); break; }
            cur = class_getSuperclass(cur);
        }
        if (isSub) {
            hook_class_tree(sub, sel, newImp, NULL);
        }
    }

    free(allClasses);
}

/*
 * MSHookMessageEx —— 1:1 复刻 substrate 的这个函数
 *
 * 替换 _class 的 _cmd 方法为 newImp，把原始 IMP 存到 *oldImp
 * 关键：同时遍历所有子类一起换（解决 KVO 子类问题！）
 */
BOOL MSHookMessageEx(Class _class, SEL _cmd, IMP newImp, IMP *oldImp) {
    if (!_class || !_cmd || !newImp) return NO;

    /* 1. 检查类有没有这个方法 */
    Method m = class_getInstanceMethod(_class, _cmd);
    if (!m) return NO;

    /* 2. 记录原始 IMP */
    IMP origIMP = method_getImplementation(m);
    if (oldImp) *oldImp = origIMP;

    /* 3. Hook 基类 + 所有子类（包括 KVO 自动生成的 NSKVONotifying_*）*/
    hook_class_tree(_class, _cmd, newImp, NULL);

    return YES;
}

/* 我们不搞 C 函数 hook，留空 */
BOOL MSHookFunction(void *symbol, void *replacement, void **old) { return NO; }
void *MSGetImageByName(const char *name) { return NULL; }
void *MSFindSymbol(void *image, const char *name) { return NULL; }
