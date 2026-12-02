/*
 * mini_fishhook.h —— 极简符号重绑（只做我们需要的 C 函数 hook）
 *
 * 为什么要它：
 *   抖音直播采集麦克风直接用 AudioUnit（AudioUnitRender），不走
 *   AVAudioEngine 的 installTapOnBus，所以 ObjC 方法 hook 打不到。
 *   AudioUnitRender 是 C 函数，只能改调用方的 GOT 指针。
 *
 *   mini_substrate 的 MSHookFunction 是空实现（返回 NO），因此这里
 *   用 fishhook 的思路：遍历进程内所有 image 的 __got / __la_symbol_ptr，
 *   把指向目标符号的槽位改绑到我们的替换函数。
 *
 * 适用范围：arm64 iOS（非 arm64e 的 auth got），已加载的 image。
 */
#pragma once

#ifdef __cplusplus
extern "C" {
#endif

/*
 * 把所有已加载 image 中对 name（不带前导下划线，如 "AudioUnitRender"）
 * 的引用重绑到 replacement。
 * original 非空时写入原函数地址（优先用 dlsym 取真实地址）。
 * 返回成功重绑的槽位数量（0 表示没人引用这个符号）。
 */
int lzkj_rebind_symbol(const char *name, void *replacement, void **original);

#ifdef __cplusplus
}
#endif
