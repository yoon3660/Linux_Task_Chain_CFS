// cv_work.cpp — 실제 영상 전처리 단계 (OpenCV). chain_stage.c가 --cv 로 실행될 때 chain_work() 대신 호출된다.
//   단계 1 (인지):  RGB → 흑백 → 가우시안 블러 5×5           입력 w*h*3 바이트 → 출력 w*h 바이트
//   단계 2 (판단):  Canny 엣지 검출 (50, 150)                입력 w*h → 출력 w*h (0/255)
//   단계 3 (제어):  윤곽선 추출(findContours) → 개수, 엣지 픽셀 수(체크섬) 기록. 결과 이미지는 저장하지 않음
// 모든 단계 단일 스레드 (cv::setNumThreads(1)). 4단계 체인에서만 쓴다.
#include <opencv2/imgproc.hpp>
#include <opencv2/imgcodecs.hpp>
#include <opencv2/core/utility.hpp>
#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>

static int g_w, g_h, g_init;
static std::string g_dir; static int g_stage_for_save = -1;

extern "C" void cv_init(int w, int h, const char *save_dir)
{
    cv::setNumThreads(1);
    g_w = w; g_h = h; g_init = 1;
    if (save_dir) g_dir = save_dir;
}

/* stage: 1..3. in/out은 공유메모리 슬롯 페이로드. frame은 저장 판단용. 반환: 제어 단계의 윤곽선 수(그 외 0) */
extern "C" long cv_work(int stage, const uint8_t *in, uint8_t *out, uint64_t frame, long *checksum)
{
    if (!g_init) { std::fprintf(stderr, "cv_work: not initialised\n"); return -1; }
    if (stage == 1) {
        cv::Mat rgb(g_h, g_w, CV_8UC3, const_cast<uint8_t *>(in));
        cv::Mat gray(g_h, g_w, CV_8UC1, out);
        cv::Mat tmp;
        cv::cvtColor(rgb, tmp, cv::COLOR_RGB2GRAY);
        cv::GaussianBlur(tmp, gray, cv::Size(5, 5), 1.4);
        if (frame == 100 && !g_dir.empty()) {           // 슬라이드용 1장: 원본과 흑백
            cv::Mat bgr; cv::cvtColor(rgb, bgr, cv::COLOR_RGB2BGR);
            cv::imwrite(g_dir + "/frame100_original.png", bgr);
            cv::imwrite(g_dir + "/frame100_gray.png", gray);
        }
        return 0;
    }
    if (stage == 2) {
        cv::Mat gray(g_h, g_w, CV_8UC1, const_cast<uint8_t *>(in));
        cv::Mat edges(g_h, g_w, CV_8UC1, out);
        cv::Canny(gray, edges, 50, 150);
        if (frame == 100 && !g_dir.empty()) cv::imwrite(g_dir + "/frame100_edges.png", edges);
        return 0;
    }
    if (stage == 3) {
        cv::Mat edges(g_h, g_w, CV_8UC1, const_cast<uint8_t *>(in));
        cv::Mat work = edges.clone();                    // findContours가 입력을 바꿀 수 있어 복사
        std::vector<std::vector<cv::Point>> contours;
        cv::findContours(work, contours, cv::RETR_LIST, cv::CHAIN_APPROX_SIMPLE);
        long n = 0;
        for (auto &c : contours) if (c.size() >= 20) n++;   // 짧은 조각 제외
        if (checksum) *checksum = cv::countNonZero(edges);
        if (frame == 100 && !g_dir.empty()) {
            cv::Mat vis; cv::cvtColor(edges, vis, cv::COLOR_GRAY2BGR);
            for (auto &c : contours) if (c.size() >= 20) cv::polylines(vis, c, false, cv::Scalar(0, 200, 255), 1);
            cv::imwrite(g_dir + "/frame100_contours.png", vis);
        }
        return n;
    }
    return 0;
}
