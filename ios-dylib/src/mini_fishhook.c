/*
 * mini_fishhook.c —— 遍历 image 重绑 C 符号（fishhook 精简版）
 *
 * 只处理 arm64 的 LC_SEGMENT_64 里：
 *   __DATA_CONST,__got        （non-lazy，绝大多数系统 API 走这里）
 *   __DATA,__got
 *   __DATA,__la_symbol_ptr    （lazy）
 *   __DATA_CONST,__la_symbol_ptr
 *
 * iOS 15+ 的 __DATA_CONST 带 SG_READ_ONLY，写之前用 vm_protect 打开
 * READ|WRITE|COPY。
 */
#include "mini_fishhook.h"

#include <stdint.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <dlfcn.h>

#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <mach/mach_vm.h>
#include <mach/vm_prot.h>
#include <sys/mman.h>

#ifndef INDIRECT_SYMBOL_LOCAL
#define INDIRECT_SYMBOL_LOCAL 0x80000000
#endif
#ifndef INDIRECT_SYMBOL_ABS
#define INDIRECT_SYMBOL_ABS 0x40000000
#endif

static int lzkj_make_writable(void *addr, size_t len) {
    long ps = sysconf(_SC_PAGESIZE);
    if (ps <= 0) ps = 16384;

    uintptr_t start = (uintptr_t)addr & ~((uintptr_t)ps - 1);
    uintptr_t end   = ((uintptr_t)addr + len + (uintptr_t)ps - 1) & ~((uintptr_t)ps - 1);

    kern_return_t kr = vm_protect(mach_task_self(),
                                  (vm_address_t)start,
                                  (vm_size_t)(end - start),
                                  false,
                                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    return kr == KERN_SUCCESS;
}

/* 解析单个 image，重绑 name 的槽位 */
static int lzkj_walk_image(const struct mach_header_64 *mh, intptr_t slide,
                           const char *name, void *repl, void **orig) {
    if (!mh || mh->magic != MH_MAGIC_64) return 0;

    const struct load_command *lc = NULL;
    const struct symtab_command *symtab = NULL;
    /* indirect symbol table 属于 LC_DYSYMTAB，不是 LC_SYMTAB —— 
     * indirectsymoff / nindirectsyms 都是 dysymtab_command 的字段 */
    const struct dysymtab_command *dysym = NULL;
    const struct segment_command_64 *linkedit = NULL;

    /* 第一遍：找 LC_SYMTAB 与 __LINKEDIT */
    lc = (const struct load_command *)((const uint8_t *)mh + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_SYMTAB) {
            symtab = (const struct symtab_command *)lc;
        } else if (lc->cmd == LC_DYSYMTAB) {
            dysym = (const struct dysymtab_command *)lc;
        } else if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strncmp(seg->segname, SEG_LINKEDIT, sizeof(seg->segname)) == 0) {
                linkedit = seg;
            }
        }
        lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
    }
    if (!symtab || !linkedit || !dysym) return 0;

    const uint8_t *le_base = (const uint8_t *)(linkedit->vmaddr + (uint64_t)slide - linkedit->fileoff);
    const struct nlist_64 *nl    = (const struct nlist_64 *)(le_base + symtab->symoff);
    const char            *strtb = (const char *)(le_base + symtab->stroff);
    const uint32_t        *ind   = (const uint32_t *)(le_base + dysym->indirectsymoff);

    int hits = 0;

    /* 第二遍：遍历含指针槽位的段 */
    lc = (const struct load_command *)((const uint8_t *)mh + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;

            int want = 0;
            if (strncmp(seg->segname, "__DATA_CONST", sizeof(seg->segname)) == 0) want = 1;
            else if (strncmp(seg->segname, "__DATA", sizeof(seg->segname)) == 0) want = 1;

            if (want && seg->nsects > 0) {
                const struct section_64 *sect = (const struct section_64 *)(seg + 1);
                for (uint32_t j = 0; j < seg->nsects; j++, sect++) {
                    uint32_t type = sect->flags & SECTION_TYPE;
                    if (type != S_LAZY_SYMBOL_POINTERS && type != S_NON_LAZY_SYMBOL_POINTERS) {
                        continue;
                    }
                    if (sect->size == 0) continue;

                    void **slots = (void **)(uintptr_t)(sect->addr + (uint64_t)slide);
                    size_t n = (size_t)(sect->size / sizeof(void *));
                    if (!lzkj_make_writable(slots, (size_t)sect->size)) continue;

                    for (size_t k = 0; k < n; k++) {
                        uint32_t slot = sect->reserved1 + (uint32_t)k;
                        if (slot >= dysym->nindirectsyms) break;

                        uint32_t idx = ind[slot];
                        if (idx == INDIRECT_SYMBOL_LOCAL || idx == INDIRECT_SYMBOL_ABS) continue;
                        if (idx >= symtab->nsyms) continue;

                        uint32_t stroff = nl[idx].n_un.n_strx;
                        if (stroff == 0 || stroff >= symtab->strsize) continue;

                        const char *sym = strtb + stroff;
                        if (sym[0] == '\0') continue;

                        /* Mach-O 符号名带一个前导下划线 */
                        const char *bare = (sym[0] == '_') ? sym + 1 : sym;
                        if (strcmp(bare, name) != 0) continue;

                        if (orig && *orig == NULL) {
                            *orig = dlsym(RTLD_DEFAULT, name);
                        }
                        if (slots[k] == repl) continue;
                        slots[k] = repl;
                        hits++;
                    }
                }
            }
        }
        lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
    }

    return hits;
}

int lzkj_rebind_symbol(const char *name, void *replacement, void **original) {
    if (!name || !replacement) return 0;

    if (original && *original == NULL) {
        *original = dlsym(RTLD_DEFAULT, name);
    }

    int total = 0;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const struct mach_header *hdr = _dyld_get_image_header(i);
        if (!hdr || hdr->magic != MH_MAGIC_64) continue;
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        int h = lzkj_walk_image((const struct mach_header_64 *)hdr, slide,
                                name, replacement, original);
        total += h;
    }
    return total;
}
