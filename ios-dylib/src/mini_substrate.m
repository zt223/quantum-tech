/*
 * mini_substrate.m — 只实现我们需要的 MSHookMessageEx
 *
 * 参考 Substrate / libhooker 开源实现
 * 核心逻辑：替换 ObjC 方法的 IMP，并遍历所有子类一起替换
 *
 * 重要：hook_class_tree 已重写为单次全量扫描 + 非递归，避免
 *       constructor 时机触发 ObjC runtime 递归死锁！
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

/*
 * 判断 sub 是否是 base 的子类（不包括 base 自己）
 * 遍历父类链，O(depth) 复杂度
 */
static BOOL is_direct_or_indirect_subclass(Class sub, Class base) {
    if (!sub || !base) return NO;
    if (sub == base) return NO;
    Class cur = class_getSuperclass(sub);
    while (cur) {
        if (cur == base) return YES;
        cur = class_getSuperclass(cur);
    }
    return NO;
}

/*
 * 核心 hook_class_tree —— 重写为单次全量扫描，非递归！
 * 1. 一次性 objc_getClassList 拿所有类
 * 2. 对每个类：先 hook 自身（如果有这个方法），再判断是不是 base 的子类
 * 3. 只用一个 while 循环，不用递归，绝对不会死锁
 *
 * 为什么不能递归：
 *   constructor 时机 ObjC runtime 还在初始化，objc_getClassList 会加锁；
 *   递归调用会再次加锁 → 死锁 → App 卡在启动黑屏！
 */
static void hook_class_tree(Class base, SEL sel, IMP newImp, IMP *oldStored) {
    /* 1. 先 hook base 自己 */
    Method m = class_getInstanceMethod(base, sel);
    if (m) {
        IMP orig = method_getImplementation(m);
        if (oldStored && !*oldStored) {
            *oldStored = orig;
        }
        method_setImplementation(m, newImp);
    }

    /* 2. 单次全量扫描拿所有类 */
    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;

    Class *all = (Class *)malloc(sizeof(Class) * total);
    if (!all) return;
    int got = objc_getClassList(all, total);

    /* 3. 遍历每个类：如果是 base 的子类且有这个方法 → hook */
    for (int i = 0; i < got; i++) {
        Class cls = all[i];
        if (!cls || cls == base) continue;
        if (!is_direct_or_indirect_subclass(cls, base)) continue;

        Method sm = class_getInstanceMethod(cls, sel);
        if (sm) {
            method_setImplementation(sm, newImp);
        }
    }

    free(all);
}

/*
 * MSHookMessageEx —— 1:1 复刻 substrate 的这个函数
 */
BOOL MSHookMessageEx(Class _class, SEL _cmd, IMP newImp, IMP *oldImp) {
    if (!_class || !_cmd || !newImp) return NO;

    /* 1. 检查类有没有这个方法 */
    Method m = class_getInstanceMethod(_class, _cmd);
    if (!m) return NO;

    /* 2. 记录原始 IMP（基类的）*/
    IMP origIMP = method_getImplementation(m);
    if (oldImp) *oldImp = origIMP;

    /* 3. Hook 基类 + 所有子类（包括 KVO 自动生成的 NSKVONotifying_*）
     *    注意：内部已经非递归单次扫描了，绝对不会死锁 */
    hook_class_tree(_class, _cmd, newImp, NULL);

    return YES;
}

/* 我们不搞 C 函数 hook，留空 */
BOOL MSHookFunction(void *symbol, void *replacement, void **old) { return NO; }
void *MSGetImageByName(const char *name) { return NULL; }
void *MSFindSymbol(void *image, const char *name) { return NULL; }
