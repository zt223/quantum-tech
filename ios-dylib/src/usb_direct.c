#include <os/log.h>
#include "usb_direct.h"
#include <pthread.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <errno.h>

static volatile int  g_running  = 0;
static pthread_t     g_thread  = NULL;
static hjud_frame_cb_t g_cb    = NULL;
static void         *g_userdata = NULL;

static void *reader_thread(void *arg) {
    // 1) 创建 server socket
    int srv = socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0) { os_log(OS_LOG_DEFAULT, "[lzkj] socket() failed: %{public}s", strerror(errno)); return NULL; }

    int yes = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family      = AF_INET;
    addr.sin_port        = htons(HJUD_PORT);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);  // 只监听 127.0.0.1

    if (bind(srv, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        os_log(OS_LOG_DEFAULT, "[lzkj] bind(:%d) failed: %{public}s", HJUD_PORT, strerror(errno));
        close(srv);
        return NULL;
    }
    if (listen(srv, 1) < 0) {
        os_log(OS_LOG_DEFAULT, "[lzkj] listen failed: %{public}s", strerror(errno));
        close(srv);
        return NULL;
    }
    os_log(OS_LOG_DEFAULT, "[lzkj] listening on 127.0.0.1:%d", HJUD_PORT);

    while (g_running) {
        // accept 加超时，方便 g_running=0 时退出
        fd_set fds; FD_ZERO(&fds); FD_SET(srv, &fds);
        struct timeval tv = { 1, 0 };
        int r = select(srv + 1, &fds, NULL, NULL, &tv);
        if (r <= 0) continue;

        int cli = accept(srv, NULL, NULL);
        if (cli < 0) { if (g_running) perror("accept"); continue; }
        os_log(OS_LOG_DEFAULT, "[lzkj] connected!");

        // recv 循环 —— iOS 线程栈只有 512KB，16MB 缓冲必须放堆上
        const size_t buf_cap = 16 * 1024 * 1024;
        uint8_t *buf = (uint8_t *)malloc(buf_cap);
        if (!buf) { os_log(OS_LOG_DEFAULT, "[lzkj] malloc 失败"); close(cli); continue; }
        size_t  pending = 0;

        while (g_running) {
            fd_set rfds; FD_ZERO(&rfds); FD_SET(cli, &rfds);
            struct timeval tv2 = { 2, 0 };
            int sel = select(cli + 1, &rfds, NULL, NULL, &tv2);
            if (sel <= 0) continue;

            ssize_t n = recv(cli, buf + pending, buf_cap - pending, 0);
            if (n <= 0) {
                os_log(OS_LOG_DEFAULT, "[lzkj] disconnected");
                break;
            }
            pending += n;

            // 循环 parse
            while (pending >= HJUD_HEADER_BYTES) {
                hjud_frame_t frame;
                size_t consumed = 0;
                int rc = hjud_parse(buf, pending, &frame, &consumed);
                if (rc == -6) {
                    // 负载还没收全 —— 等下一包，绝不能丢弃
                    break;
                }
                if (rc < 0) {
                    // 真坏帧：找下一个 "HJUD" 重新同步
                    size_t i = 1;
                    while (i + 4 <= pending && memcmp(buf + i, "HJUD", 4) != 0) i++;
                    memmove(buf, buf + i, pending - i);
                    pending -= i;
                    if (pending < HJUD_HEADER_BYTES) break;
                    continue;
                }
                if (g_cb) g_cb(&frame, g_userdata);
                if (consumed > pending) { pending = 0; break; }
                memmove(buf, buf + consumed, pending - consumed);
                pending -= consumed;
            }
        }
        free(buf);
        close(cli);
    }
    close(srv);
    return NULL;
}

int usb_direct_start(hjud_frame_cb_t cb, void *userdata) {
    if (g_running) return 0;
    g_cb = cb;
    g_userdata = userdata;
    g_running = 1;
    if (pthread_create(&g_thread, NULL, reader_thread, NULL) != 0) {
        g_running = 0;
        return -1;
    }
    os_log(OS_LOG_DEFAULT, "[lzkj] usb_direct started");
    return 0;
}

void usb_direct_stop(void) {
    if (!g_running) return;
    g_running = 0;
    if (g_thread) {
        pthread_join(g_thread, NULL);
        g_thread = NULL;
    }
}

int usb_direct_is_running(void) { return g_running; }
