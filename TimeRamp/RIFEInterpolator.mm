#import "RIFEInterpolator.h"
#if __has_include(<ncnn/net.h>)
#include <ncnn/net.h>
#include <ncnn/layer.h>
#else
#include <net.h>
#include <layer.h>
#endif
#include <algorithm>
#include <cmath>
#include <vector>
#include <dispatch/dispatch.h>

static NSError *RIFEErr(NSString *msg) {
    return [NSError errorWithDomain:@"RIFE" code:1 userInfo:@{NSLocalizedDescriptionKey: msg}];
}

namespace {
// rife.Warp: bilinear backward warp, border clamp. bottom0 = image/feature (c,h,w), bottom1 = flow (>=2 ch, same w,h).
class RifeWarp : public ncnn::Layer {
public:
    RifeWarp() { one_blob_only = false; support_inplace = false; }
    int forward(const std::vector<ncnn::Mat>& bottoms, std::vector<ncnn::Mat>& tops, const ncnn::Option& opt) const override {
        const ncnn::Mat& img = bottoms[0];
        const ncnn::Mat& flow = bottoms[1];
        const int w = img.w, h = img.h, c = img.c;
        if (flow.w != w || flow.h != h || flow.c < 2) return -1;
        ncnn::Mat& out = tops[0];
        out.create(w, h, c, (size_t)4u, opt.blob_allocator);
        if (out.empty()) return -100;
        const float* fx = flow.channel(0);
        const float* fy = flow.channel(1);
        std::vector<const float*> srcs(c);
        std::vector<float*> dsts(c);
        for (int q = 0; q < c; q++) { srcs[q] = img.channel(q); dsts[q] = out.channel(q); }
        dispatch_apply((size_t)h, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t yy) {
            const int y = (int)yy;
            for (int x = 0; x < w; x++) {
                const float sx = std::min(std::max((float)x + fx[y * w + x], 0.f), (float)(w - 1));
                const float sy = std::min(std::max((float)y + fy[y * w + x], 0.f), (float)(h - 1));
                const int x0 = (int)sx, y0 = (int)sy;
                const int x1 = std::min(x0 + 1, w - 1), y1 = std::min(y0 + 1, h - 1);
                const float ax = sx - x0, ay = sy - y0;
                for (int q = 0; q < c; q++) {
                    const float* s = srcs[q];
                    const float top = s[y0 * w + x0] * (1.f - ax) + s[y0 * w + x1] * ax;
                    const float bot = s[y1 * w + x0] * (1.f - ax) + s[y1 * w + x1] * ax;
                    dsts[q][y * w + x] = top * (1.f - ay) + bot * ay;
                }
            }
        });
        return 0;
    }
};
DEFINE_LAYER_CREATOR(RifeWarp)

ncnn::Mat PrepareInput(CVPixelBufferRef pb, int wp, int hp) {
    const int w = (int)CVPixelBufferGetWidth(pb), h = (int)CVPixelBufferGetHeight(pb);
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    ncnn::Mat rgb = ncnn::Mat::from_pixels((const unsigned char *)CVPixelBufferGetBaseAddress(pb),
                                           ncnn::Mat::PIXEL_BGRA2RGB, w, h, (int)CVPixelBufferGetBytesPerRow(pb));
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    const float norm[3] = {1 / 255.f, 1 / 255.f, 1 / 255.f};
    rgb.substract_mean_normalize(nullptr, norm);
    ncnn::Mat padded;
    ncnn::copy_make_border(rgb, padded, 0, hp - h, 0, wp - w, ncnn::BORDER_REPLICATE, 0.f);
    return padded;
}

void LerpMat(const ncnn::Mat& a, const ncnn::Mat& b, float t, ncnn::Mat& o) {
    o.create(a.w, a.h, a.c, (size_t)4u);
    const int n = a.w * a.h;
    for (int q = 0; q < a.c; q++) {
        const float* pa = a.channel(q);
        const float* pb = b.channel(q);
        float* po = o.channel(q);
        for (int i = 0; i < n; i++) po[i] = pa[i] + (pb[i] - pa[i]) * t;
    }
}

void NegMat(const ncnn::Mat& a, ncnn::Mat& o) {
    o.create(a.w, a.h, a.c, (size_t)4u);
    const int n = a.w * a.h;
    for (int q = 0; q < a.c; q++) {
        const float* pa = a.channel(q);
        float* po = o.channel(q);
        for (int i = 0; i < n; i++) po[i] = -pa[i];
    }
}

NSString *FindFile(NSString *dir, NSString *prefix, NSString *ext) {
    NSArray<NSString *> *items = [[[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil] sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *f in items) {
        if ([f hasPrefix:prefix] && [f.pathExtension isEqualToString:ext]) return [dir stringByAppendingPathComponent:f];
    }
    return nil;
}

// Returns nil on success, otherwise an error message. Finds <prefix>*.param and <prefix>*.bin in dir.
NSString *LoadNet(ncnn::Net& net, NSString *dir, NSString *prefix, BOOL useGPU) {
    (void)useGPU;
#if NCNN_VULKAN
    net.opt.use_vulkan_compute = useGPU;
    if (useGPU) { net.opt.use_fp16_packed = true; net.opt.use_fp16_storage = true; net.opt.use_fp16_arithmetic = false; }
#endif
    NSString *p = FindFile(dir, prefix, @"param");
    NSString *b = FindFile(dir, prefix, @"bin");
    if (!p || !b) return [NSString stringWithFormat:@"Missing %@ .param/.bin in %@", prefix, dir.lastPathComponent];
    net.register_custom_layer("rife.Warp", RifeWarp_layer_creator);
    if (net.load_param(p.UTF8String) != 0 || net.load_model(b.UTF8String) != 0)
        return [NSString stringWithFormat:@"Could not load %@ model", prefix];
    return nil;
}

BOOL WriteOutput(const ncnn::Mat& res, int w, int h, int wp, int hp, CVPixelBufferRef output) {
    ncnn::Mat crop;
    ncnn::copy_cut_border(res, crop, 0, hp - h, 0, wp - w);
    const float s255[3] = {255.f, 255.f, 255.f};
    crop.substract_mean_normalize(nullptr, s255);
    CVPixelBufferLockBaseAddress(output, 0);
    crop.to_pixels((unsigned char *)CVPixelBufferGetBaseAddress(output), ncnn::Mat::PIXEL_RGB2BGRA, (int)CVPixelBufferGetBytesPerRow(output));
    CVPixelBufferUnlockBaseAddress(output, 0);
    return YES;
}

// Anime model (flownet + contextnet + fusionnet): synthesizes the exact midpoint between a and b.
// Flow is 2-channel, symmetric: img0 is warped by +flow, img1 by -flow (as in the fusionnet graph).
bool AnimeMid(ncnn::Net& flowNet, ncnn::Net& ctxNet, ncnn::Net& fusionNet,
              const ncnn::Mat& a, const ncnn::Mat& b, ncnn::Mat& out) {
    ncnn::Mat flow;
    {
        ncnn::Extractor ex = flowNet.create_extractor();
        ex.input("input0", a);
        ex.input("input1", b);
        if (ex.extract("flow", flow) != 0) return false;
    }
    ncnn::Mat nflow;
    NegMat(flow, nflow);
    const char *names[4] = {"f1", "f2", "f3", "f4"};
    ncnn::Mat c0[4], c1[4];
    {
        ncnn::Extractor ex = ctxNet.create_extractor();
        ex.input("input.1", a);
        ex.input("flow.1", nflow);
        for (int i = 0; i < 4; i++) if (ex.extract(names[i], c0[i]) != 0) return false;
    }
    {
        ncnn::Extractor ex = ctxNet.create_extractor();
        ex.input("input.1", b);
        ex.input("flow.1", flow);
        for (int i = 0; i < 4; i++) if (ex.extract(names[i], c1[i]) != 0) return false;
    }
    ncnn::Extractor ex = fusionNet.create_extractor();
    ex.input("img0", a);
    ex.input("img1", b);
    ex.input("flow", flow);
    ex.input("3", c0[0]); ex.input("4", c0[1]); ex.input("5", c0[2]); ex.input("6", c0[3]);
    ex.input("7", c1[0]); ex.input("8", c1[1]); ex.input("9", c1[2]); ex.input("10", c1[3]);
    return ex.extract("output", out) == 0;
}
}

@implementation RIFEInterpolator {
    ncnn::Net _flow;
    ncnn::Net _ctx;
    ncnn::Net _fusion;
    RIFEModelKind _kind;
}

- (nullable instancetype)initWithModel:(RIFEModelKind)model directory:(NSString *)directory useGPU:(BOOL)useGPU error:(NSError **)error {
    if ((self = [super init])) {
        _kind = model;
        NSString *msg = nil;
        if (model == RIFEModelKindV4) {
            msg = LoadNet(_flow, directory, @"flownet", useGPU);
        } else if (model == RIFEModelKindAnime) {
            msg = LoadNet(_flow, directory, @"flownet", useGPU);
            if (!msg) msg = LoadNet(_ctx, directory, @"contextnet", useGPU);
            if (!msg) msg = LoadNet(_fusion, directory, @"fusionnet", useGPU);
        } else {
            msg = @"Unknown RIFE model";
        }
        if (msg) {
            if (error) *error = RIFEErr(msg);
            return nil;
        }
    }
    return self;
}

- (BOOL)interpolateFrom:(CVPixelBufferRef)a to:(CVPixelBufferRef)b t:(float)t output:(CVPixelBufferRef)output error:(NSError **)error {
    const int w = (int)CVPixelBufferGetWidth(a), h = (int)CVPixelBufferGetHeight(a);
    for (CVPixelBufferRef pb : {a, b, output}) {
        if ((int)CVPixelBufferGetWidth(pb) != w || (int)CVPixelBufferGetHeight(pb) != h ||
            CVPixelBufferGetPixelFormatType(pb) != kCVPixelFormatType_32BGRA) {
            if (error) *error = RIFEErr(@"Buffers must be 32BGRA and the same size");
            return NO;
        }
    }
    const int wp = (w + 31) / 32 * 32, hp = (h + 31) / 32 * 32;
    ncnn::Mat in0 = PrepareInput(a, wp, hp), in1 = PrepareInput(b, wp, hp);
    ncnn::Mat res;

    if (_kind == RIFEModelKindV4) {
        ncnn::Mat ts(wp, hp, 1);
        ts.fill(t);
        ncnn::Extractor ex = _flow.create_extractor();
        ex.input("in0", in0);
        ex.input("in1", in1);
        ex.input("in2", ts);
        if (ex.extract("out0", res) != 0) {
            if (error) *error = RIFEErr(@"RIFE v4 inference failed");
            return NO;
        }
    } else {
        // Midpoint-only model: binary subdivision toward t, then a short linear blend for the remainder.
        ncnn::Mat lo = in0, hi = in1;
        float tl = 0.f, th = 1.f;
        bool done = false;
        for (int d = 0; d < 2 && !done; d++) {
            const float mid = (tl + th) * 0.5f;
            ncnn::Mat m;
            if (!AnimeMid(_flow, _ctx, _fusion, lo, hi, m)) {
                if (error) *error = RIFEErr(@"RIFE anime inference failed");
                return NO;
            }
            if (std::fabs(t - mid) < 0.03f) { res = m; done = true; }
            else if (t < mid) { hi = m; th = mid; }
            else { lo = m; tl = mid; }
        }
        if (!done) LerpMat(lo, hi, (t - tl) / (th - tl), res);
    }
    return WriteOutput(res, w, h, wp, hp, output);
}
@end
