#include <os/log.h>
#include "usb_direct.h"
#include "vtb_decoder.h"
#include <pthread.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <errno.h>
#include <sys/time.h>

static volatile int  g_running  = 0;
static volatile int  g_connected = 0;
static pthread_t     g_thread  = NULL;
static hjud_frame_cb_t g_cb    = NULL;
static void         *g_userdata = NULL;

/* 面板统计（跨线程读写，全部走原子） */
static long     g_video_frames = 0;
static long     g_video_bytes  = 0;
static uint64_t g_last_us      = 0;

/* 监听/连接 fd —— usb_direct_stop() 靠 shutdown 立刻唤醒 select，
 * 否则面板上关开关会把主线程 join 挂住最多 2 秒（卡 UI）。 */
static volatile int g_srv_fd = -1;
static volatile int g_cli_fd = -1;

static uint64_t now_us(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (uint64_t)tv.tv_sec * 1000000ULL + (uint64_t)tv.tv_usec;
}

/* ===== 控制帧闭环：收到 HELLO 回 HELLO_ACK，收到 PING 回 PONG =====
 * 原版 VCam receiver 必做这一步。此前自研 dylib 只解析不回复，
 * 导致 PC 端 wait_for_hello_ack 超时 + 心跳 7s 无 PONG 反复重连。
 * generation 必须与收到的帧一致（PC 端按 generation 校验）。
 */
/* 四海 PC 端 stable-sender.js 的握手验收条件（逐字段）：
 *   payload.accepted === true
 *   Number(payload.version) === 1          <- v41 之前缺这个，四海直接判
 *                                             "VCAM USB 接收端版本或媒体格式不兼容"
 *   payload.codec === "h264-annexb"         （或 audio-only 模式下 codec:"none"）
 *   payload.media !== "audio-only"
 *   payload.audio === "pcm_s16le"
 * 只补 version + media，其余字段原样保留；四海不校验 ACK 的 generation/sequence。
 */
static void reply_hello_ack(int cli, uint32_t generation) {
    static const char ack_json[] =
        "{\"accepted\":true,\"version\":1,\"codec\":\"h264-annexb\",\"media\":\"video\","
        "\"audio\":\"pcm_s16le\",\"width\":1080,\"height\":1920,\"fps\":30,"
        "\"max_video_bytes\":8388608}";
    uint8_t out[64 + sizeof(ack_json)];
    size_t n = hjud_build(out, sizeof(out), HJUD_HELLO_ACK, 0, generation, 0,
                          now_us(), (const uint8_t *)ack_json, sizeof(ack_json) - 1);
    if (n == 0) return;
    ssize_t w = send(cli, out, n, 0);
    if (w < 0) os_log(OS_LOG_DEFAULT, "[lzkj] send HELLO_ACK failed: %{public}s", strerror(errno));
    else       os_log(OS_LOG_DEFAULT, "[lzkj] HELLO_ACK sent (version=1), gen=%u", generation);
}

static void reply_pong(int cli, uint32_t generation) {
    uint8_t out[64];
    size_t n = hjud_build(out, sizeof(out), HJUD_PONG, 0, generation, 0, now_us(), NULL, 0);
    if (n) send(cli, out, n, 0);
}

static void *reader_thread(void *arg) {
    // 1) 创建 server socket
    int srv = socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0) {
        os_log(OS_LOG_DEFAULT, "[lzkj] socket() failed: %{public}s", strerror(errno));
        g_running = 0;
        return NULL;
    }

    int yes = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    g_srv_fd = srv;

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family      = AF_INET;
    addr.sin_port        = htons(HJUD_PORT);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);  // 只监听 127.0.0.1

    if (bind(srv, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        os_log(OS_LOG_DEFAULT, "[lzkj] bind(:%d) failed: %{public}s", HJUD_PORT, strerror(errno));
        close(srv);
        g_running = 0;
        return NULL;
    }
    if (listen(srv, 1) < 0) {
        os_log(OS_LOG_DEFAULT, "[lzkj] listen failed: %{public}s", strerror(errno));
        close(srv);
        g_running = 0;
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
        g_cli_fd = cli;
        g_connected = 1;
        __atomic_store_n(&g_video_frames, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&g_video_bytes, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&g_last_us, 0, __ATOMIC_RELAXED);
        os_log(OS_LOG_DEFAULT, "[lzkj] connected!");

        // recv 循环 —— iOS 线程栈只有 512KB，缓冲必须放堆上。
        // 4MB 足够（单帧最大 8MB 的极端情况交给 hjud_parse 的 -6 分片逻辑），
        // 以前 16MB 在内存紧张的机器上会加重 Jetsam 风险。
        const size_t buf_cap = 4 * 1024 * 1024;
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
                // 控制帧闭环 —— 必须在回调业务层之前回复
                if (frame.type == HJUD_HELLO) {
                    reply_hello_ack(cli, frame.generation);
                } else if (frame.type == HJUD_PING) {
                    reply_pong(cli, frame.generation);
                }
                if (frame.type == HJUD_VIDEO && frame.payload_len > 0) {
                    __atomic_add_fetch(&g_video_frames, 1, __ATOMIC_RELAXED);
                    __atomic_add_fetch(&g_video_bytes, (long)frame.payload_len, __ATOMIC_RELAXED);
                    __atomic_store_n(&g_last_us, now_us(), __ATOMIC_RELAXED);
                }
                if (g_cb) g_cb(&frame, g_userdata);
                if (consumed > pending) { pending = 0; break; }
                memmove(buf, buf + consumed, pending - consumed);
                pending -= consumed;
            }
        }
        free(buf);
        close(cli);
        g_cli_fd = -1;
        g_connected = 0;
        /* 断开就把解码会话作废：下一次连接一定从干净会话 + 关键帧开始。
         * 以前会话跨连接复用，上一次被坏帧打坏（kVTInvalidSessionErr -12903）
         * 之后，新连接所有帧都会失败，只能重启 App 才能恢复。 */
        vtb_decoder_reset();
    }
    g_srv_fd = -1;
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
    /* 先 shutdown 把阻塞在 select/recv 的线程叫醒，再 join —— 否则主线程要等最多 2 秒 */
    if (g_cli_fd >= 0) shutdown(g_cli_fd, SHUT_RDWR);
    if (g_srv_fd >= 0) shutdown(g_srv_fd, SHUT_RDWR);
    if (g_thread) {
        pthread_join(g_thread, NULL);
        g_thread = NULL;
    }
    g_connected = 0;
    g_cli_fd = -1;
    os_log(OS_LOG_DEFAULT, "[lzkj] usb_direct stopped");
}

int usb_direct_is_running(void) { return g_running; }

void usb_direct_get_stats(usb_direct_stats_t *out) {
    if (!out) return;
    out->running      = g_running ? 1 : 0;
    out->connected    = g_connected ? 1 : 0;
    out->video_frames = (uint64_t)__atomic_load_n(&g_video_frames, __ATOMIC_RELAXED);
    out->video_bytes  = (uint64_t)__atomic_load_n(&g_video_bytes, __ATOMIC_RELAXED);
    out->last_us      = __atomic_load_n(&g_last_us, __ATOMIC_RELAXED);
}
