#import "MotionBlurKit.h"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <vector>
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

// BEGIN_FLOWINTERP
inline float LumaOf(const float* c) { return 0.25f * c[0] + 0.5f * c[1] + 0.25f * c[2]; }

// Bilinear read of a 2-channel flow grid at flow-grid position (gx, gy). Nearest reads leave stair steps that show up as wobbling lines.
inline void FlowAt(const float* f, int fw, int fh, int stride, float gx, float gy, float* o) {
    gx = std::min(std::max(gx, 0.f), (float)(fw - 1));
    gy = std::min(std::max(gy, 0.f), (float)(fh - 1));
    const int x0 = (int)gx, y0 = (int)gy, x1 = std::min(x0 + 1, fw - 1), y1 = std::min(y0 + 1, fh - 1);
    const float ax = gx - (float)x0, ay = gy - (float)y0;
    const float* p00 = f + y0 * stride + x0 * 2; const float* p10 = f + y0 * stride + x1 * 2;
    const float* p01 = f + y1 * stride + x0 * 2; const float* p11 = f + y1 * stride + x1 * 2;
    for (int c = 0; c < 2; c++) o[c] = (p00[c] * (1.f - ax) + p10[c] * ax) * (1.f - ay) + (p01[c] * (1.f - ax) + p11[c] * ax) * ay;
}

// Median flow vector (the camera move) and the share of vectors within tol flow-pixels of it (how rigid the move is).
inline void GlobalMotion(const float* f, int fw, int fh, int stride, float tol, float* gx, float* gy, float* cov) {
    std::vector<float> xs, ys;
    const int sx = std::max(1, fw / 48), sy = std::max(1, fh / 36);
    for (int y = sy / 2; y < fh; y += sy)
        for (int x = sx / 2; x < fw; x += sx) {
            const float* v = f + y * stride + x * 2;
            if (std::isfinite(v[0]) && std::isfinite(v[1])) { xs.push_back(v[0]); ys.push_back(v[1]); }
        }
    if (xs.empty()) { *gx = 0.f; *gy = 0.f; *cov = 0.f; return; }
    std::vector<float> a = xs, b = ys;
    std::nth_element(a.begin(), a.begin() + a.size() / 2, a.end());
    std::nth_element(b.begin(), b.begin() + b.size() / 2, b.end());
    *gx = a[a.size() / 2]; *gy = b[b.size() / 2];
    int n = 0;
    for (size_t i = 0; i < xs.size(); i++) if (std::hypot(xs[i] - *gx, ys[i] - *gy) < tol) n++;
    *cov = (float)n / (float)xs.size();
}

// Pull a pixel's flow onto the global move when it only differs by noise: inside tol it becomes exactly the camera move (rigid, lines stay
// straight), between tol and 2 tol it blends back to its own flow, beyond that it keeps its own flow (a character moving on its own).
inline void SnapToGlobal(float& fx, float& fy, float gx, float gy, float tol) {
    const float rx = fx - gx, ry = fy - gy;
    const float r = std::sqrt(rx * rx + ry * ry);
    if (r >= 2.f * tol) return;
    const float s = r <= tol ? 0.f : (r - tol) / tol;
    fx = gx + rx * s; fy = gy + ry * s;
}

// In-between frame at time t from frames a (t = 0) and b (t = 1), using flow a->b (fab) and b->a (fba), any resolution.
// Flow from the in-between frame to each neighbour uses Super SloMo's linear combination of the two flows:
//   F_t0 = -(1-t) t F_01 + t^2 F_10      F_t1 = (1-t)^2 F_01 - t (1-t) F_10
// g01 / g10 are the global (camera) flows in flow-grid pixels; snapTol is in output pixels.
// Occlusion statistics of the last interpolate call (share of pixels whose forward/backward flows disagree).
static std::atomic<long> gOcc(0), gPix(0);

inline float PixLuma(const uint8_t* p) { return 0.25f * p[0] + 0.5f * p[1] + 0.25f * p[2]; }

// Edge-aware flow regularization (joint bilateral): a pixel's vector is averaged with its four grid neighbours, each weighted by how similar the
// image is there. Inside flat fills vectors stay smooth; across a dark ink line the weight collapses so vectors do not bleed over it.
inline void FlowEdgeAware(const float* f, int fw, int fh, int fstride, float gx, float gy, float step,
                          const uint8_t* img, int w, int h, int istride, int x, int y, float reg, float* o) {
    float v0[2]; FlowAt(f, fw, fh, fstride, gx, gy, v0);
    if (reg <= 0.01f) { o[0] = v0[0]; o[1] = v0[1]; return; }
    const float l0 = PixLuma(img + y * istride + x * 4);
    const int s = std::max(1, (int)std::ceil(step));
    static const int dx[4] = { -1, 1, 0, 0 }, dy[4] = { 0, 0, -1, 1 };
    float sx = v0[0], sy = v0[1], sw = 1.f;
    for (int k = 0; k < 4; k++) {
        const int nx = std::min(std::max(x + dx[k] * s, 0), w - 1), ny = std::min(std::max(y + dy[k] * s, 0), h - 1);
        const float wgt = reg * std::exp(-std::fabs(PixLuma(img + ny * istride + nx * 4) - l0) / 12.f);
        float vn[2]; FlowAt(f, fw, fh, fstride, gx + (float)dx[k], gy + (float)dy[k], vn);
        sx += wgt * vn[0]; sy += wgt * vn[1]; sw += wgt;
    }
    o[0] = sx / sw; o[1] = sy / sw;
}

inline void FlowInterpolateRGBA(const uint8_t* a, const uint8_t* b, int w, int h, int astride, int bstride,
                                const float* fab, int abw, int abh, int abstride, float g01x, float g01y,
                                const float* fba, int baw, int bah, int bastride, float g10x, float g10y,
                                float snapTol, float occlRange, float reg, float sign, float t, uint8_t* dst, int dstride) {
    const float abfx = (float)abw / (float)w, abfy = (float)abh / (float)h, abvx = (float)w / (float)abw, abvy = (float)h / (float)abh;
    const float bafx = (float)baw / (float)w, bafy = (float)bah / (float)h, bavx = (float)w / (float)baw, bavy = (float)h / (float)bah;
    const float maxMove = 0.2f * (float)std::max(w, h);
    const float c01 = (1.f - t) * t, c10 = t * t, c11 = (1.f - t) * (1.f - t);
    const float G01x = g01x * abvx * sign, G01y = g01y * abvy * sign, G10x = g10x * bavx * sign, G10y = g10y * bavy * sign;
    ParallelRows(h, [=](int y) {
        long occRow = 0;
        for (int x = 0; x < w; x++) {
            float v01[2], v10[2];
            FlowEdgeAware(fab, abw, abh, abstride, ((float)x + 0.5f) * abfx - 0.5f, ((float)y + 0.5f) * abfy - 0.5f, abvx, a, w, h, astride, x, y, reg, v01);
            FlowEdgeAware(fba, baw, bah, bastride, ((float)x + 0.5f) * bafx - 0.5f, ((float)y + 0.5f) * bafy - 0.5f, bavx, b, w, h, bstride, x, y, reg, v10);
            float f01x = v01[0] * abvx * sign, f01y = v01[1] * abvy * sign;
            float f10x = v10[0] * bavx * sign, f10y = v10[1] * bavy * sign;
            SnapToGlobal(f01x, f01y, G01x, G01y, snapTol);
            SnapToGlobal(f10x, f10y, G10x, G10y, snapTol);
            const float t0x = -c01 * f01x + c10 * f10x, t0y = -c01 * f01y + c10 * f10y;
            const float t1x = c11 * f01x - c01 * f10x, t1y = c11 * f01y - c01 * f10y;
            const bool reliable = std::isfinite(t0x) && std::isfinite(t0y) && std::isfinite(t1x) && std::isfinite(t1y) &&
                                  std::fabs(t0x) < maxMove && std::fabs(t0y) < maxMove && std::fabs(t1x) < maxMove && std::fabs(t1y) < maxMove;
            float ca[4], cb[4], out[4];
            uint8_t* o = dst + y * dstride + x * 4;
            if (!reliable) {                                   // garbage flow: keep the nearer frame untouched
                SampleRGBA(t < 0.5f ? a : b, w, h, t < 0.5f ? astride : bstride, (float)x, (float)y, out);
                for (int c = 0; c < 4; c++) o[c] = (uint8_t)(out[c] + 0.5f);
                continue;
            }
            SampleRGBA(a, w, h, astride, (float)x + t0x, (float)y + t0y, ca);
            SampleRGBA(b, w, h, bstride, (float)x + t1x, (float)y + t1y, cb);
            // Forward-backward check: the backward flow where the forward vector lands should point back. If not, that frame has no match here.
            float pb[2], pf[2];
            FlowAt(fba, baw, bah, bastride, ((float)x + f01x + 0.5f) * bafx - 0.5f, ((float)y + f01y + 0.5f) * bafy - 0.5f, pb);
            FlowAt(fab, abw, abh, abstride, ((float)x + f10x + 0.5f) * abfx - 0.5f, ((float)y + f10y + 0.5f) * abfy - 0.5f, pf);
            const float e01 = std::hypot(f01x + pb[0] * bavx * sign, f01y + pb[1] * bavy * sign);
            const float e10 = std::hypot(f10x + pf[0] * abvx * sign, f10y + pf[1] * abvy * sign);
            const float thr = 1.f + 0.05f * std::max(std::hypot(f01x, f01y), std::hypot(f10x, f10y));
            const bool occA = e01 > thr, occB = e10 > thr;
            if (occA || occB) {
                occRow++;
                const float* pick = (occA && occB) ? (t < 0.5f ? ca : cb) : (occA ? ca : cb);   // use the frame that still has the pixel
                float un[4];
                if (occA && occB) SampleRGBA(t < 0.5f ? a : b, w, h, t < 0.5f ? astride : bstride, (float)x, (float)y, un);
                for (int c = 0; c < 4; c++) { out[c] = (occA && occB) ? un[c] : pick[c]; o[c] = (uint8_t)(std::min(std::max(out[c], 0.f), 255.f) + 0.5f); }
                continue;
            }
            // Both samples should show the same thing. If not, the pixel is occluded in one frame: trust the nearer frame.
            const float diff = std::fabs(LumaOf(ca) - LumaOf(cb));
            const float conf = std::min(std::max(1.f - (diff - 8.f) / occlRange, 0.f), 1.f);
            const float* nearest = t < 0.5f ? ca : cb;
            for (int c = 0; c < 4; c++) {
                const float mix = (1.f - t) * ca[c] + t * cb[c];
                out[c] = conf * mix + (1.f - conf) * nearest[c];
                o[c] = (uint8_t)(std::min(std::max(out[c], 0.f), 255.f) + 0.5f);
            }
        }
        gOcc += occRow; gPix += w;
    });
}
// END_FLOWINTERP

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

+ (BOOL)interpolate:(CVPixelBufferRef)a b:(CVPixelBufferRef)b flowAB:(CVPixelBufferRef)flowAB flowBA:(CVPixelBufferRef)flowBA
               sign:(float)sign t:(float)t smooth:(float)smooth edge:(float)edge output:(CVPixelBufferRef)output {
    if (CVPixelBufferGetPixelFormatType(flowAB) != kCVPixelFormatType_TwoComponent32Float ||
        CVPixelBufferGetPixelFormatType(flowBA) != kCVPixelFormatType_TwoComponent32Float ||
        CVPixelBufferGetPixelFormatType(a) != kCVPixelFormatType_32BGRA || CVPixelBufferGetPixelFormatType(b) != kCVPixelFormatType_32BGRA ||
        CVPixelBufferGetPixelFormatType(output) != kCVPixelFormatType_32BGRA ||
        CVPixelBufferGetWidth(a) != CVPixelBufferGetWidth(output) || CVPixelBufferGetHeight(a) != CVPixelBufferGetHeight(output) ||
        CVPixelBufferGetWidth(b) != CVPixelBufferGetWidth(output) || CVPixelBufferGetHeight(b) != CVPixelBufferGetHeight(output)) return NO;
    CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(flowAB, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(flowBA, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(output, 0);
    const float *pab = (const float *)CVPixelBufferGetBaseAddress(flowAB);
    const float *pba = (const float *)CVPixelBufferGetBaseAddress(flowBA);
    const int abw = (int)CVPixelBufferGetWidth(flowAB), abh = (int)CVPixelBufferGetHeight(flowAB), abs_ = (int)(CVPixelBufferGetBytesPerRow(flowAB) / 4);
    const int baw = (int)CVPixelBufferGetWidth(flowBA), bah = (int)CVPixelBufferGetHeight(flowBA), bas_ = (int)(CVPixelBufferGetBytesPerRow(flowBA) / 4);
    float g1x, g1y, c1, g2x, g2y, c2;
    GlobalMotion(pab, abw, abh, abs_, 0.006f * (float)abw, &g1x, &g1y, &c1);
    GlobalMotion(pba, baw, bah, bas_, 0.006f * (float)baw, &g2x, &g2y, &c2);
    const int ow = (int)CVPixelBufferGetWidth(output), oh = (int)CVPixelBufferGetHeight(output);
    gOcc = 0; gPix = 0;
    FlowInterpolateRGBA((const uint8_t *)CVPixelBufferGetBaseAddress(a), (const uint8_t *)CVPixelBufferGetBaseAddress(b), ow, oh,
                        (int)CVPixelBufferGetBytesPerRow(a), (int)CVPixelBufferGetBytesPerRow(b),
                        pab, abw, abh, abs_, g1x, g1y, pba, baw, bah, bas_, g2x, g2y,
                        0.003f * (float)std::max(ow, oh) * (0.25f + 1.5f * std::min(std::max(smooth, 0.f), 1.f)),
                        60.f - 40.f * std::min(std::max(edge, 0.f), 1.f), std::min(std::max(smooth, 0.f), 1.f), sign, std::min(std::max(t, 0.f), 1.f),
                        (uint8_t *)CVPixelBufferGetBaseAddress(output), (int)CVPixelBufferGetBytesPerRow(output));
    CVPixelBufferUnlockBaseAddress(output, 0);
    CVPixelBufferUnlockBaseAddress(flowBA, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(flowAB, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    return YES;
}

+ (float)lastOcclusionRatio { const long n = gPix.load(); return n > 0 ? (float)gOcc.load() / (float)n : 0.f; }

+ (BOOL)globalMotion:(CVPixelBufferRef)flow x:(float *)gx y:(float *)gy coverage:(float *)coverage {
    if (CVPixelBufferGetPixelFormatType(flow) != kCVPixelFormatType_TwoComponent32Float) return NO;
    CVPixelBufferLockBaseAddress(flow, kCVPixelBufferLock_ReadOnly);
    const int fw = (int)CVPixelBufferGetWidth(flow);
    GlobalMotion((const float *)CVPixelBufferGetBaseAddress(flow), fw, (int)CVPixelBufferGetHeight(flow),
                 (int)(CVPixelBufferGetBytesPerRow(flow) / 4), 0.006f * (float)fw, gx, gy, coverage);
    CVPixelBufferUnlockBaseAddress(flow, kCVPixelBufferLock_ReadOnly);
    return YES;
}
@end
