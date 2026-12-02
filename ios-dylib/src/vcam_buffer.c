#include "vcam_buffer.h"
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static CVImageBufferRef *g_buf = NULL;
static uint64_t         *g_pts  = NULL;
static int              g_cap   = 0;
static int              g_head  = 0;   // 下一个写入位置
static int              g_count  = 0;

int vcam_buffer_init(int capacity) {
    pthread_mutex_lock(&g_lock);
    if (g_buf) { pthread_mutex_unlock(&g_lock); return 0; }
    g_cap  = capacity > 0 ? capacity : 4;
    g_buf  = calloc(g_cap, sizeof(CVImageBufferRef));
    g_pts  = calloc(g_cap, sizeof(uint64_t));
    g_head = 0;
    g_count = 0;
    pthread_mutex_unlock(&g_lock);
    return 0;
}

void vcam_buffer_free(void) {
    pthread_mutex_lock(&g_lock);
    if (g_buf) {
        for (int i = 0; i < g_count; i++) {
            int idx = (g_head - g_count + i + g_cap) % g_cap;
            if (g_buf[idx]) CFRelease(g_buf[idx]);
        }
        free(g_buf); g_buf = NULL;
        free(g_pts); g_pts = NULL;
    }
    g_cap = g_head = g_count = 0;
    pthread_mutex_unlock(&g_lock);
}

void vcam_buffer_push(CVImageBufferRef pixel, uint64_t pts_us) {
    if (!pixel) return;
    pthread_mutex_lock(&g_lock);
    if (!g_buf) { pthread_mutex_unlock(&g_lock); return; }
    if (g_count == g_cap) {
        // 满了：覆盖最旧的那一格（g_head 就是最旧格），先释放它
        if (g_buf[g_head]) { CFRelease(g_buf[g_head]); g_buf[g_head] = NULL; }
        g_count--;
    }
    g_buf[g_head] = CVBufferRetain(pixel);
    g_pts[g_head] = pts_us;
    g_head = (g_head + 1) % g_cap;
    g_count++;
    pthread_mutex_unlock(&g_lock);
}

CVImageBufferRef vcam_buffer_pop_latest(uint64_t *pts_us) {
    pthread_mutex_lock(&g_lock);
    if (!g_buf || g_count == 0) { pthread_mutex_unlock(&g_lock); return NULL; }
    int latest = (g_head - 1 + g_cap) % g_cap;
    CVImageBufferRef ref = CVBufferRetain(g_buf[latest]);
    if (pts_us) *pts_us = g_pts[latest];
    pthread_mutex_unlock(&g_lock);
    return ref;
}

int vcam_buffer_count(void) {
    pthread_mutex_lock(&g_lock);
    int c = g_count;
    pthread_mutex_unlock(&g_lock);
    return c;
}
