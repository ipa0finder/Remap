#import "MotionBlurKit.h"
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <dispatch/dispatch.h>

namespace {
// BEGIN_BLUR
template <typename F> inline void ParallelRows(int h, F fn) {
#ifdef __APPLE__
    dispatch_apply((size_t)h, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t y) { fn((int)y); });
#else
    for (int y = 0; y < h; y++) fn(y);
#endif
}

inline void SampleRGBA(const uint8_t* src, int w, int h, int stride, float px, float py, float* out) {
    const float sx = std::min(std::max(px, 0.f), (float)(w - 1));
    const float sy = std::min(std::max(py, 0.f), (float)(h - 1));
    const int x0 = (int)sx, y0 = (int)sy;
    const int x1 = std::min(x0 + 1, w - 1), y1 = std::min(y0 + 1, h - 1);
    const float ax = sx - (float)x0, ay = sy - (float)y0;
    const uint8_t* p00 = src + y0 * stride + x0 * 4;
    const uint8_t* p10 = src + y0 * stride + x1 * 4;
    const uint8_t* p01 = src + y1 * stride + x0 * 4;
    const uint8_t* p11 = src + y1 * stride + x1 * 4;
    for (int c = 0; c < 4; c++) {
        const float top = p00[c] * (1.f - ax) + p10[c] * ax;
        const float bot = p01[c] * (1.f - ax) + p11[c] * ax;
        out[c] = top * (1.f - ay) + bot * ay;
    }
}

// Smears each pixel along its flow vector. flow: (x, y) float pairs, fstride in floats per row, any resolution.
inline void MotionBlurRGBA(const uint8_t* src, int w, int h, int stride,
                           const float* flow, int fw, int fh, int fstride,
                           float sign, float span, float s0, float s1, uint8_t* dst, int dstride) {
    const float fx = (float)fw / (float)w, fy = (float)fh / (float)h;
    const float vx = (float)w / (float)fw, vy = (float)h / (float)fh;
    const float maxSmear = 0.12f * (float)std::max(w, h);       // flow errors must not smear across the whole frame
    ParallelRows(h, [=](int y) {
        const int ify = std::min((int)(((float)y + 0.5f) * fy), fh - 1);
        for (int x = 0; x < w; x++) {
            const int ifx = std::min((int)(((float)x + 0.5f) * fx), fw - 1);
            const float* v = flow + ify * fstride + ifx * 2;
            float dx = v[0] * vx * sign * span, dy = v[1] * vy * sign * span;
            float mag = std::sqrt(dx * dx + dy * dy) * (s1 - s0);
            uint8_t* o = dst + y * dstride + x * 4;
            if (!(mag > 0.5f)) {                                  // no motion (or NaN): keep the pixel
                const uint8_t* s = src + y * stride + x * 4;
                o[0] = s[0]; o[1] = s[1]; o[2] = s[2]; o[3] = s[3];
                continue;
            }
            if (mag > maxSmear) { const float k = maxSmear / mag; dx *= k; dy *= k; mag = maxSmear; }
            // One sample every ~1.7 px of smear, nearest pixel: the average hides the stepping and this is several times faster than bilinear at 1 px spacing.
            const int n = std::min(20, std::max(3, (int)std::ceil(mag * 0.6f) + 1));
            float acc[4] = {0.f, 0.f, 0.f, 0.f};
            for (int i = 0; i < n; i++) {
                const float s = s0 + (s1 - s0) * (float)i / (float)(n - 1);
                const int sx = std::min(std::max((int)((float)x + s * dx + 0.5f), 0), w - 1);
                const int sy = std::min(std::max((int)((float)y + s * dy + 0.5f), 0), h - 1);
                const uint8_t* sp = src + sy * stride + sx * 4;
                acc[0] += sp[0]; acc[1] += sp[1]; acc[2] += sp[2]; acc[3] += sp[3];
            }
            for (int c = 0; c < 4; c++) o[c] = (uint8_t)(acc[c] / (float)n + 0.5f);
        }
    });
}

// +1 when moving frame a's pixels along +flow lands on frame b's matching content, -1 otherwise.
inline float FlowSign(const uint8_t* a, const uint8_t* b, int w, int h, int stride,
                      const float* flow, int fw, int fh, int fstride) {
    const float fx = (float)fw / (float)w, fy = (float)fh / (float)h;
    const float vx = (float)w / (float)fw, vy = (float)h / (float)fh;
    double ep = 0, em = 0;
    int n = 0;
    auto luma = [&](const uint8_t* img, float px, float py) {
        float c[4];
        SampleRGBA(img, w, h, stride, px, py, c);
        return 0.25f * c[0] + 0.5f * c[1] + 0.25f * c[2];
    };
    for (int y = 8; y < h - 8; y += 6) {
        for (int x = 8; x < w - 8; x += 6) {
            const int ify = std::min((int)(((float)y + 0.5f) * fy), fh - 1);
            const int ifx = std::min((int)(((float)x + 0.5f) * fx), fw - 1);
            const float* v = flow + ify * fstride + ifx * 2;
            const float dx = v[0] * vx, dy = v[1] * vy;
            const float m = std::sqrt(dx * dx + dy * dy);
            if (!(m > 1.f) || m > 0.2f * (float)std::max(w, h)) continue;
            const float la = luma(a, (float)x, (float)y);
            ep += std::fabs(la - luma(b, (float)x + dx, (float)y + dy));
            em += std::fabs(la - luma(b, (float)x - dx, (float)y - dy));
            n++;
        }
    }
    if (n < 20) return 1.f;
    return ep <= em ? 1.f : -1.f;
}
// END_BLUR
}

@implementation MotionBlurKit

+ (float)flowSignFromA:(CVPixelBufferRef)a b:(CVPixelBufferRef)b flow:(CVPixelBufferRef)flow {
    if (CVPixelBufferGetPixelFormatType(flow) != kCVPixelFormatType_TwoComponent32Float) return 1.f;
    CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(flow, kCVPixelBufferLock_ReadOnly);
    const float s = FlowSign((const uint8_t *)CVPixelBufferGetBaseAddress(a), (const uint8_t *)CVPixelBufferGetBaseAddress(b),
                             (int)CVPixelBufferGetWidth(a), (int)CVPixelBufferGetHeight(a), (int)CVPixelBufferGetBytesPerRow(a),
                             (const float *)CVPixelBufferGetBaseAddress(flow), (int)CVPixelBufferGetWidth(flow),
                             (int)CVPixelBufferGetHeight(flow), (int)(CVPixelBufferGetBytesPerRow(flow) / 4));
    CVPixelBufferUnlockBaseAddress(flow, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    return s;
}

+ (BOOL)blur:(CVPixelBufferRef)src flow:(CVPixelBufferRef)flow sign:(float)sign span:(float)span
        from:(float)s0 to:(float)s1 output:(CVPixelBufferRef)output {
    if (CVPixelBufferGetPixelFormatType(flow) != kCVPixelFormatType_TwoComponent32Float ||
        CVPixelBufferGetPixelFormatType(src) != kCVPixelFormatType_32BGRA ||
        CVPixelBufferGetPixelFormatType(output) != kCVPixelFormatType_32BGRA ||
        CVPixelBufferGetWidth(src) != CVPixelBufferGetWidth(output) || CVPixelBufferGetHeight(src) != CVPixelBufferGetHeight(output)) return NO;
    CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(flow, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(output, 0);
    MotionBlurRGBA((const uint8_t *)CVPixelBufferGetBaseAddress(src), (int)CVPixelBufferGetWidth(src), (int)CVPixelBufferGetHeight(src),
                   (int)CVPixelBufferGetBytesPerRow(src),
                   (const float *)CVPixelBufferGetBaseAddress(flow), (int)CVPixelBufferGetWidth(flow), (int)CVPixelBufferGetHeight(flow),
                   (int)(CVPixelBufferGetBytesPerRow(flow) / 4), sign, span, s0, s1,
                   (uint8_t *)CVPixelBufferGetBaseAddress(output), (int)CVPixelBufferGetBytesPerRow(output));
    CVPixelBufferUnlockBaseAddress(output, 0);
    CVPixelBufferUnlockBaseAddress(flow, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    return YES;
}
@end
