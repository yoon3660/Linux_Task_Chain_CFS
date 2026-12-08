/*
 * chain_stage.c — 체인의 한 단계 (보통 chain_run이 fork/exec로 실행한다)
 *
 *   ./chain_stage --role {sensor|perception|planning|control|stageK} --stages N
 *                 --chain-id 1 --stage N --lat-ns 2000000
 *                 --work-us 2000 --period-ms 100 --frames 3000
 *                 --out results/<run_id>/
 *   (chain_run이 추가로 넘김: --shm-fd --in-fd --out-fd --payload-bytes --passes
 *                            [--input-dir DIR [--png]] [--live])
 *
 * 입력 방식 (센서 단계):
 *   synthetic     RAM의 더미 버퍼를 일정 주기로 복사
 *   kitti (.rgb)  변환해 둔 원시 RGB를 RAM에 올려 두고 일정 주기로 복사
 *   png           KITTI 원본 PNG를 매 프레임 디스크에서 읽어 디코딩하고, 원본 촬영 시각(timestamps.txt)대로 재생.
 *                 e2e의 시작점(t_sensor)은 디코딩이 끝나 프레임이 메모리에 준비된 시각이다 (다른 입력과 같은 정의).
 *                 디코딩에 걸린 시간은 sensor_start_ns 열로 따로 남긴다.
 *
 * 프레임은 공유메모리 링(슬롯 8개)에 있고, 파이프로는 24바이트 토큰만 보낸다.
 * control 단계가 results/<run_id>/frames.csv 를 쓴다 (측정 중에는 메모리에만 모으고 끝에 한 번에 씀).
 */
#include "chain.h"
#include <dirent.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_PNG
#define STBI_NO_SIMD
#include "stb_image.h"

static int    g_role = -1;
static long   g_chain_id = 1, g_stage_arg = -1, g_lat_ns = 2000000;
static long   g_work_us = 0, g_period_ms = 100, g_frames = 3000, g_passes = -1;
static const char *g_out = NULL, *g_input_dir = NULL;
static int    g_shm_fd = -1, g_in_fd = -1, g_out_fd = -1, g_live = 0, g_png = 0, g_stages = CHAIN_STAGES;
static int    g_cv = 0, g_img_w = 0, g_img_h = 0;      /* --cv: 실제 영상 전처리 (cv_work.cpp, chain_stage_cv 빌드에서만) */
#ifdef CHAIN_CV
void cv_init(int w, int h, const char *save_dir);
long cv_work(int stage, const uint8_t *in, uint8_t *out, uint64_t frame, long *checksum);
#else
static void cv_init(int w, int h, const char *d) { (void)w; (void)h; (void)d; fprintf(stderr, "--cv needs chain_stage_cv (make CV=1)\n"); exit(2); }
static long cv_work(int s, const uint8_t *i, uint8_t *o, uint64_t f, long *c) { (void)s; (void)i; (void)o; (void)f; (void)c; return 0; }
#endif
static size_t g_payload = 64 * 1024;

static void die(const char *msg)
{
    fprintf(stderr, "[%s] FATAL: %s (%s)\n", g_role >= 0 ? stage_role(g_role, g_stages) : "?", msg, strerror(errno));
    exit(1);
}

/* 연산 반복 횟수를 정하지 않고 단독 실행했을 때만 쓰는 보정 (보통은 chain_run이 --passes로 넘김) */
static long calibrate(size_t len, long work_us)
{
    if (work_us <= 0) return 0;
    uint8_t *a = malloc(len), *b = malloc(len);
    memset(a, 1, len);
    long passes = 0;
    uint64_t t = now_ns();
    do { chain_work(a, b, len, 1); passes++; } while (now_ns() - t < 50000000ull);
    double per = (double)(now_ns() - t) / passes;
    free(a); free(b);
    long n = (long)(work_us * 1000.0 / per);
    return n < 1 ? 1 : n;
}

/* ---- KITTI 입력: <dir> 안의 .rgb 파일들 를 정렬해서 전부 RAM에 ---- */
struct frameset { uint8_t **data; int n; };
static int cmpstr(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }
static void load_rgb_dir(const char *dir, size_t expect, struct frameset *fs)
{
    DIR *d = opendir(dir);
    if (!d) die("opendir input-dir");
    char **names = NULL; int n = 0, cap = 0; struct dirent *e;
    while ((e = readdir(d))) {
        size_t L = strlen(e->d_name);
        if (L < 5 || strcmp(e->d_name + L - 4, ".rgb")) continue;
        if (n == cap) { cap = cap ? cap * 2 : 512; names = realloc(names, cap * sizeof *names); }
        names[n++] = strdup(e->d_name);
    }
    closedir(d);
    if (!n) { fprintf(stderr, "no .rgb files in %s\n", dir); exit(1); }
    qsort(names, n, sizeof *names, cmpstr);
    fs->n = n; fs->data = calloc(n, sizeof *fs->data);
    for (int i = 0; i < n; i++) {
        char path[4096]; snprintf(path, sizeof path, "%s/%s", dir, names[i]);
        struct stat st;
        if (stat(path, &st) || (size_t)st.st_size != expect) {
            fprintf(stderr, "frame size mismatch: %s (%lld bytes, expected %zu)\n", path, (long long)st.st_size, expect);
            exit(1);
        }
        int fd = open(path, O_RDONLY);
        fs->data[i] = malloc(expect);
        if (fd < 0 || read_all(fd, fs->data[i], expect)) die("read frame");
        close(fd); free(names[i]);
    }
    free(names);
}

/* ---- 실제 입력 경로: <dir>/image_02/data/NNNNNNNNNN.png + <dir>/image_02/timestamps.txt ---- */
struct pngset { char **path; uint64_t *ts_ns; int n; };
static uint64_t parse_kitti_ts(const char *line)   /* "2011-09-26 13:08:24.967930880" → 그날 0시 기준 ns */
{
    int h, m; double sec;
    if (sscanf(line, "%*d-%*d-%*d %d:%d:%lf", &h, &m, &sec) != 3) return 0;
    return ((uint64_t)h * 3600 + (uint64_t)m * 60) * 1000000000ull + (uint64_t)(sec * 1e9);
}
static void load_png_dir(const char *dir, struct pngset *ps)
{
    char path[4096];
    snprintf(path, sizeof path, "%s/image_02/timestamps.txt", dir);
    FILE *f = fopen(path, "r");
    if (!f) { snprintf(path, sizeof path, "%s/timestamps.txt", dir); f = fopen(path, "r"); }
    if (!f) die("open timestamps.txt (image_02/ 또는 바로 아래)");
    char line[256]; int n = 0, cap = 0;
    while (fgets(line, sizeof line, f)) {
        if (n == cap) { cap = cap ? cap * 2 : 512; ps->ts_ns = realloc(ps->ts_ns, cap * sizeof *ps->ts_ns); ps->path = realloc(ps->path, cap * sizeof *ps->path); }
        ps->ts_ns[n] = parse_kitti_ts(line);
        snprintf(path, sizeof path, "%s/image_02/data/%010d.png", dir, n);
        if (access(path, R_OK)) snprintf(path, sizeof path, "%s/data/%010d.png", dir, n);
        if (access(path, R_OK)) { fprintf(stderr, "png not found for frame %d: %s\n", n, path); exit(1); }
        ps->path[n++] = strdup(path);
    }
    fclose(f);
    if (n < 2) { fprintf(stderr, "timestamps.txt too short\n"); exit(1); }
    ps->n = n;
}
/* 디스크에서 PNG를 읽어 RGB로 디코딩해 dst에 쓴다. 크기가 다르면 중단 */
static void decode_png_into(const char *path, uint8_t *dst, size_t expect)
{
    int w, h, c;
    uint8_t *px = stbi_load(path, &w, &h, &c, 3);
    if (!px) { fprintf(stderr, "png decode failed: %s\n", path); exit(1); }
    if ((size_t)w * h * 3 != expect) { fprintf(stderr, "png size mismatch: %s %dx%d (expected %zu bytes)\n", path, w, h, expect); exit(1); }
    memcpy(dst, px, expect);
    stbi_image_free(px);
}

/* control이 모으는 한 줄 */
struct row { uint64_t frame, t_sensor, s[CHAIN_STAGES_MAX], e[CHAIN_STAGES_MAX], rdp[CHAIN_STAGES_MAX], rdw[CHAIN_STAGES_MAX], e2e; long cv_n, cv_sum; };

static void run_sensor(uint8_t *base, size_t slot_bytes)
{
    struct frameset fs = {0};
    struct pngset ps = {0};
    uint8_t *synth = NULL;
    if (g_png) load_png_dir(g_input_dir, &ps);
    else if (g_input_dir) load_rgb_dir(g_input_dir, g_payload, &fs);
    else { synth = malloc(g_payload); for (size_t i = 0; i < g_payload; i++) synth[i] = (uint8_t)(i * 2654435761u >> 24); }

    /* png: 원본 촬영 시각대로 재생. 시퀀스가 끝나면 마지막 간격만큼 쉬고 처음부터 반복 */
    uint64_t span = 0;
    if (g_png) span = ps.ts_ns[ps.n - 1] - ps.ts_ns[0] + (ps.ts_ns[ps.n - 1] - ps.ts_ns[0]) / (ps.n - 1);

    uint64_t t_base = now_ns() + 200000000ull; /* 0.2초 뒤 첫 프레임: 모든 단계가 준비될 시간 */
    uint64_t next = t_base;
    for (long f = 0; f < g_frames; f++) {
        if (g_png) next = t_base + (uint64_t)(f / ps.n) * span + (ps.ts_ns[f % ps.n] - ps.ts_ns[0]);
        struct timespec ts = { .tv_sec = (time_t)(next / 1000000000ull), .tv_nsec = (long)(next % 1000000000ull) };
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &ts, NULL);
        if (!g_png) next += (uint64_t)g_period_ms * 1000000ull;

        uint32_t slot = (uint32_t)(f % RING_SLOTS);
        uint8_t *sp = slot_ptr(base, slot_bytes, 0, slot);
        struct slot_hdr *h = (struct slot_hdr *)sp;
        uint64_t t0 = now_ns();
        struct slot_hdr nh; memset(&nh, 0, sizeof nh);
        nh.len = g_payload; nh.start_ns[0] = t0;
        if (g_png) {
            decode_png_into(ps.path[f % ps.n], sp + SLOT_HDR_BYTES, g_payload);   /* 디스크 읽기 + 디코딩 = 실제 입력 경로 */
            nh.t_sensor_ns = now_ns();                                            /* 프레임이 메모리에 준비된 시각 */
        } else {
            nh.t_sensor_ns = t0;
            const uint8_t *src = g_input_dir ? fs.data[f % fs.n] : synth;
            memcpy(sp + SLOT_HDR_BYTES, src, g_payload);       /* 센서가 프레임을 슬롯에 씀 */
        }
        nh.end_ns[0] = now_ns();
        nh.frame = UINT64_MAX;                                  /* frame은 마지막에 써서 '완성'을 표시 */
        memcpy(h, &nh, sizeof nh);
        h->frame = (uint64_t)f;
        struct chain_token tk = { .frame = (uint64_t)f, .slot = slot, .stage = 0, .t_send_ns = nh.end_ns[0] };
        if (write_all(g_out_fd, &tk, sizeof tk)) die("write token");
    }
}

static void run_consumer(uint8_t *base, size_t slot_bytes)
{
    int s = g_role, last = g_stages - 1, in_ring = s - 1, out_ring = (s < last) ? s : -1;
    uint8_t *scratch = (s == last) ? malloc(g_payload) : NULL;
    struct row *rows = (s == last) ? calloc((size_t)g_frames, sizeof *rows) : NULL;
    long nrows = 0;

    for (long f = 0; f < g_frames; f++) {
        struct chain_token tk;
        uint64_t rd0 = read_run_delay();
        int r = read_all(g_in_fd, &tk, sizeof tk);           /* 여기서 잠들었다가 깨어난다 */
        uint64_t start = now_ns();
        uint64_t rd1 = read_run_delay();
        if (r == 1) break;
        if (r < 0) die("read token");

        uint8_t *ip = slot_ptr(base, slot_bytes, in_ring, tk.slot);
        struct slot_hdr h; memcpy(&h, ip, sizeof h);
        if (h.frame != tk.frame) { fprintf(stderr, "[%s] ring overrun: slot frame %llu != token %llu\n",
                                           stage_role(s, g_stages), (unsigned long long)h.frame, (unsigned long long)tk.frame); exit(3); }
        h.start_ns[s] = start;
        h.rd_wake_ns[s] = rd1 - rd0;

        uint32_t oslot = (uint32_t)(tk.frame % RING_SLOTS);
        uint8_t *op = (out_ring >= 0) ? slot_ptr(base, slot_bytes, out_ring, oslot) : NULL;
        long cv_n = 0, cv_sum = 0;
        if (g_cv) cv_n = cv_work(s, ip + SLOT_HDR_BYTES, op ? op + SLOT_HDR_BYTES : scratch, tk.frame, &cv_sum);
        else chain_work(ip + SLOT_HDR_BYTES, op ? op + SLOT_HDR_BYTES : scratch, h.len, g_passes);

        /* 연산 도중 앞 단계가 같은 슬롯을 덮어썼는지 다시 확인 */
        if (((struct slot_hdr *)ip)->frame != tk.frame) { fprintf(stderr, "[%s] ring overrun during work\n", stage_role(s, g_stages)); exit(3); }

        uint64_t rd2 = read_run_delay();
        uint64_t end = now_ns();
        h.rd_proc_ns[s] = rd2 - rd1;
        h.end_ns[s] = end;

        if (op) {
            uint64_t fr = h.frame; h.frame = UINT64_MAX;       /* frame은 마지막에 써서 '완성'을 표시 */
            memcpy(op, &h, sizeof h);
            ((struct slot_hdr *)op)->frame = fr;
            struct chain_token ot = { .frame = fr, .slot = oslot, .stage = (uint32_t)s, .t_send_ns = now_ns() };
            if (write_all(g_out_fd, &ot, sizeof ot)) die("write token");
        } else {
            struct row *w = &rows[nrows++];
            w->frame = h.frame; w->t_sensor = h.t_sensor_ns;
            memcpy(w->s, h.start_ns, sizeof w->s); memcpy(w->e, h.end_ns, sizeof w->e);
            memcpy(w->rdp, h.rd_proc_ns, sizeof w->rdp); memcpy(w->rdw, h.rd_wake_ns, sizeof w->rdw);
            w->e2e = end - h.t_sensor_ns;
            w->cv_n = cv_n; w->cv_sum = cv_sum;
            if (!g_live && nrows % 100 == 0)
                fprintf(stderr, "[control] %ld/%ld frames\r", nrows, g_frames);
            if (g_live) {
                double ms = w->e2e / 1e6;
                int bars = (int)(ms * 2); if (bars > 60) bars = 60;
                char bar[64]; memset(bar, '#', (size_t)bars); bar[bars] = 0;
                fprintf(stderr, "%6llu  e2e %7.2f ms  wait %6.2f/%6.2f/%6.2f ms  %s\n",
                        (unsigned long long)w->frame, ms, w->rdw[1] / 1e6, w->rdw[2] / 1e6, w->rdw[last] / 1e6, bar);
            }
        }
    }

    if (rows) {
        char path[4096]; snprintf(path, sizeof path, "%s/frames.csv", g_out);
        FILE *fp = fopen(path, "w");
        if (!fp) die("open frames.csv");
        /* iface-v1 6.4의 열 순서 그대로 + 맨 뒤에 추가 열 (변경 규칙: 추가는 맨 뒤에만)
         * perc = 단계 1, plan = 단계 2, ctrl = 마지막 단계. 단계가 4개보다 많으면 3..last-1 단계를 그 뒤에 붙인다.
         * 단계가 3개면 plan 열은 ctrl과 같은 값, 2개면 perc·plan 모두 ctrl 값 */
        int p1 = (1 < last) ? 1 : last, p2 = (2 < last) ? 2 : last;
        fprintf(fp, "frame,t_sensor_ns,perc_start_ns,perc_end_ns,plan_start_ns,plan_end_ns,ctrl_start_ns,ctrl_end_ns,"
                    "e2e_ns,rd_perc_ns,rd_plan_ns,rd_ctrl_ns,sensor_end_ns,wk_perc_ns,wk_plan_ns,wk_ctrl_ns,sensor_start_ns");
        for (int k = 3; k < last; k++) fprintf(fp, ",s%d_start_ns,s%d_end_ns,rd_s%d_ns,wk_s%d_ns", k, k, k, k);
        if (g_cv) fprintf(fp, ",cv_contours,cv_edge_pixels");
        fprintf(fp, "\n");
        for (long i = 0; i < nrows; i++) {
            struct row *w = &rows[i];
            fprintf(fp, "%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu",
                (unsigned long long)w->frame, (unsigned long long)w->t_sensor,
                (unsigned long long)w->s[p1], (unsigned long long)w->e[p1],
                (unsigned long long)w->s[p2], (unsigned long long)w->e[p2],
                (unsigned long long)w->s[last], (unsigned long long)w->e[last],
                (unsigned long long)w->e2e,
                (unsigned long long)w->rdp[p1], (unsigned long long)w->rdp[p2], (unsigned long long)w->rdp[last],
                (unsigned long long)w->e[0],
                (unsigned long long)w->rdw[p1], (unsigned long long)w->rdw[p2], (unsigned long long)w->rdw[last],
                (unsigned long long)w->s[0]);
            for (int k = 3; k < last; k++)
                fprintf(fp, ",%llu,%llu,%llu,%llu", (unsigned long long)w->s[k], (unsigned long long)w->e[k],
                        (unsigned long long)w->rdp[k], (unsigned long long)w->rdw[k]);
            if (g_cv) fprintf(fp, ",%ld,%ld", w->cv_n, w->cv_sum);
            fprintf(fp, "\n");
        }
        fclose(fp);
        fprintf(stderr, "[control] wrote %ld rows to %s\n", nrows, path);
    }
}

static void usage(void)
{
    fprintf(stderr, "usage: chain_stage --role R --shm-fd N [--in-fd N] [--out-fd N] --payload-bytes N\n"
                    "       [--chain-id N] [--stage N] [--lat-ns N] [--work-us N] [--passes N]\n"
                    "       [--period-ms N] [--frames N] [--out DIR] [--input-dir DIR [--png]] [--stages N] [--live]\n");
    exit(2);
}

int main(int argc, char **argv)
{
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i], *v = (i + 1 < argc) ? argv[i + 1] : NULL;
#define OPT(name) (!strcmp(a, name) && v && ++i)
        if (OPT("--role")) {
            if (!strcmp(v, "sensor")) g_role = 0;
            else if (!strcmp(v, "control")) g_role = -2;          /* 마지막 단계: --stages를 다 읽은 뒤 정함 */
            else if (!strcmp(v, "perception")) g_role = 1;
            else if (!strcmp(v, "planning")) g_role = 2;
            else if (!strncmp(v, "stage", 5)) g_role = atoi(v + 5) - 1;
        }
        else if (OPT("--stages"))        g_stages = atoi(v);
        else if (OPT("--chain-id"))      g_chain_id = atol(v);
        else if (OPT("--stage"))         g_stage_arg = atol(v);
        else if (OPT("--lat-ns"))        g_lat_ns = atol(v);
        else if (OPT("--work-us"))       g_work_us = atol(v);
        else if (OPT("--passes"))        g_passes = atol(v);
        else if (OPT("--period-ms"))     g_period_ms = atol(v);
        else if (OPT("--frames"))        g_frames = atol(v);
        else if (OPT("--out"))           g_out = v;
        else if (OPT("--input-dir"))     g_input_dir = v;
        else if (OPT("--shm-fd"))        g_shm_fd = atoi(v);
        else if (OPT("--in-fd"))         g_in_fd = atoi(v);
        else if (OPT("--out-fd"))        g_out_fd = atoi(v);
        else if (OPT("--payload-bytes")) g_payload = (size_t)atoll(v);
        else if (!strcmp(a, "--live"))   g_live = 1;
        else if (!strcmp(a, "--png"))    g_png = 1;
        else if (!strcmp(a, "--cv"))     g_cv = 1;
        else if (OPT("--img-w"))         g_img_w = atoi(v);
        else if (OPT("--img-h"))         g_img_h = atoi(v);
        else usage();
#undef OPT
    }
    if (g_stages < 2 || g_stages > CHAIN_STAGES_MAX) { fprintf(stderr, "--stages must be 2..%d\n", CHAIN_STAGES_MAX); exit(2); }
    if (g_role == -2) g_role = g_stages - 1;
    if (g_role < 0 || g_role >= g_stages || g_shm_fd < 0) usage();
    if (g_role > ST_SENSOR && g_in_fd < 0) usage();
    if (g_role < g_stages - 1 && g_out_fd < 0) usage();
    if (g_role == g_stages - 1 && !g_out) usage();
    if (g_cv) {
        if (g_stages != 4 || g_img_w <= 0 || g_img_h <= 0) { fprintf(stderr, "--cv needs --stages 4 and --img-w/--img-h\n"); exit(2); }
        if (g_role > 0) cv_init(g_img_w, g_img_h, g_out);
    }
    if (g_png && !g_input_dir) usage();

    prctl(PR_SET_NAME, stage_comm(g_role, g_stages), 0, 0, 0);    /* ftrace·perf에서 단계 이름으로 보이게 */

    unsigned int stage = (g_stage_arg > 0) ? (unsigned)g_stage_arg : (unsigned)(g_role + 1);
    /* 패치 커널인지 sysctl 파일로 먼저 확인한다.
     * 주의: 6.5 이후 커널에서는 451번이 cachestat라서, 확인 없이 부르면 엉뚱한 콜이 실행된다. */
    if (g_chain_id != 0) {
        if (access(SYSCTL_CHAIN_POLICY, F_OK) != 0) {
            if (g_role == ST_SENSOR) fprintf(stderr, "[warn] chain kernel not detected (%s missing): running as baseline\n", SYSCTL_CHAIN_POLICY);
        } else {
            long r = sched_set_chain(0, (unsigned)g_chain_id, stage, (uint64_t)g_lat_ns);
            if (r < 0 && errno == ENOSYS) {
                if (g_role == ST_SENSOR) fprintf(stderr, "[warn] sched_set_chain: ENOSYS, running as baseline\n");
            } else if (r < 0) {
                fprintf(stderr, "[%s] sched_set_chain(stage=%u, lat=%ld) failed: %s\n", stage_role(g_role, g_stages), stage, g_lat_ns, strerror(errno));
                exit(4);   /* 패치 커널인데 등록 실패 = 측정이 무의미하므로 바로 중단 */
            }
        }
    }

    size_t slot_bytes = slot_bytes_for(g_payload);
    size_t total = slot_bytes * RING_SLOTS * (size_t)(g_stages - 1);
    uint8_t *base = mmap(NULL, total, PROT_READ | PROT_WRITE, MAP_SHARED, g_shm_fd, 0);
    if (base == MAP_FAILED) die("mmap shm");

    if (g_role != ST_SENSOR && g_passes < 0) g_passes = calibrate(g_payload, g_work_us);

    if (g_role == ST_SENSOR) run_sensor(base, slot_bytes);
    else run_consumer(base, slot_bytes);

    if (g_in_fd >= 0) close(g_in_fd);
    if (g_out_fd >= 0) close(g_out_fd);
    return 0;
}
