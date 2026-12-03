#import "RIFEInterpolator.h"
#if __has_include(<ncnn/net.h>)
#include <ncnn/net.h>
#include <ncnn/layer.h>
#else
#include <net.h>
#include <layer.h>
#endif
#include <algorithm>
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
        out.create(w, h, c, 4u, opt.blob_allocator);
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
}

@implementation RIFEInterpolator {
    ncnn::Net _net;
    RIFEModelKind _kind;
}

- (nullable instancetype)initWithModel:(RIFEModelKind)model directory:(NSString *)directory useGPU:(BOOL)useGPU error:(NSError **)error {
    if ((self = [super init])) {
        _kind = model;
        (void)useGPU;
        if (model != RIFEModelKindV4) {
            if (error) *error = RIFEErr(@"RIFE anime backend is not implemented yet");
            return nil;
        }
#if NCNN_VULKAN
        _net.opt.use_vulkan_compute = useGPU;
        if (useGPU) { _net.opt.use_fp16_packed = true; _net.opt.use_fp16_storage = true; _net.opt.use_fp16_arithmetic = false; }
#endif
        _net.register_custom_layer("rife.Warp", RifeWarp_layer_creator);
        NSString *param = [directory stringByAppendingPathComponent:@"flownet.param"];
        NSString *bin = [directory stringByAppendingPathComponent:@"flownet.bin"];
        if (_net.load_param(param.UTF8String) != 0 || _net.load_model(bin.UTF8String) != 0) {
            if (error) *error = RIFEErr([NSString stringWithFormat:@"Could not load RIFE model from %@", directory]);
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
    ncnn::Mat ts(wp, hp, 1);
    ts.fill(t);

    ncnn::Extractor ex = _net.create_extractor();
    ex.input("in0", in0);
    ex.input("in1", in1);
    ex.input("in2", ts);
    ncnn::Mat res;
    if (ex.extract("out0", res) != 0) {
        if (error) *error = RIFEErr(@"RIFE inference failed");
        return NO;
    }
    ncnn::Mat crop;
    ncnn::copy_cut_border(res, crop, 0, hp - h, 0, wp - w);
    const float s255[3] = {255.f, 255.f, 255.f};
    crop.substract_mean_normalize(nullptr, s255);

    CVPixelBufferLockBaseAddress(output, 0);
    crop.to_pixels((unsigned char *)CVPixelBufferGetBaseAddress(output), ncnn::Mat::PIXEL_RGB2BGRA, (int)CVPixelBufferGetBytesPerRow(output));
    CVPixelBufferUnlockBaseAddress(output, 0);
    return YES;
}
@end
