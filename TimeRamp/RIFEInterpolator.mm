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
#include <string>
#include <map>
#include <fstream>
#include <sstream>
#include <cstdlib>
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

// BEGIN_SIZE
// Expected size of the .bin that belongs to a .param (weights stored as fp16 or fp32, each with a 4-byte tag).
size_t ExpectedBinSize(const std::string& path, bool fp16) {
    std::ifstream f(path);
    std::string line;
    if (!std::getline(f, line)) return 0;
    if (!std::getline(f, line)) return 0;
    int layerCount = 0;
    { std::istringstream is(line); is >> layerCount; }
    size_t total = 0;
    for (int i = 0; i < layerCount && std::getline(f, line); i++) {
        std::istringstream is(line);
        std::string type, name, tok;
        int nin = 0, nout = 0;
        is >> type >> name >> nin >> nout;
        for (int k = 0; k < nin + nout; k++) is >> tok;
        std::map<int, long> P;
        while (is >> tok) {
            const size_t eq = tok.find('=');
            if (eq == std::string::npos) continue;
            const int key = atoi(tok.substr(0, eq).c_str());
            if (key < 0) continue;
            P[key] = atol(tok.substr(eq + 1).c_str());
        }
        auto g = [&](int k) -> long { auto it = P.find(k); return it == P.end() ? 0 : it->second; };
        long w = 0, b = 0;
        if (type == "Convolution" || type == "ConvolutionDepthWise" || type == "Deconvolution" || type == "DeconvolutionDepthWise") {
            w = g(6); if (g(5)) b = g(0);
        } else if (type == "InnerProduct") {
            w = g(2); if (g(1)) b = g(0);
        } else if (type == "PReLU") {
            total += 4 * (size_t)g(0);
            continue;
        } else {
            continue;
        }
        total += 4 + (fp16 ? (((size_t)w * 2 + 3) / 4 * 4) : (size_t)w * 4) + 4 * (size_t)b;
    }
    return total;
}
// END_SIZE

// Finds a model anywhere under root by CONTENT, not by file name: a .param containing marker, and the .bin whose size matches it.
BOOL FindModel(NSString *root, NSString *marker, NSString **paramOut, NSString **binOut, NSString **detail) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *params = [NSMutableArray array];
    NSMutableArray<NSString *> *bins = [NSMutableArray array];
    for (NSString *rel in [fm enumeratorAtPath:root]) {
        NSString *full = [root stringByAppendingPathComponent:rel];
        if ([rel.pathExtension isEqualToString:@"param"]) [params addObject:full];
        else if ([rel.pathExtension isEqualToString:@"bin"]) [bins addObject:full];
    }
    [params sortUsingSelector:@selector(compare:)];
    NSMutableString *binList = [NSMutableString string];
    for (NSString *b in bins) {
        const unsigned long long sz = [[fm attributesOfItemAtPath:b error:nil] fileSize];
        [binList appendFormat:@"%@ (%llu) ", b.lastPathComponent, sz];
    }
    NSString *need = nil;
    for (NSString *p in params) {
        NSString *txt = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
        if (!txt || [txt rangeOfString:marker].location == NSNotFound) continue;
        const unsigned long long e16 = ExpectedBinSize(p.UTF8String, true), e32 = ExpectedBinSize(p.UTF8String, false);
        need = [NSString stringWithFormat:@"%@ needs a .bin of %llu bytes", p.lastPathComponent, e16];
        for (NSString *b in bins) {
            const unsigned long long sz = [[fm attributesOfItemAtPath:b error:nil] fileSize];
            if (sz == e16 || sz == e32) { *paramOut = p; *binOut = b; return YES; }
        }
    }
    if (need) *detail = [NSString stringWithFormat:@"%@; .bin files in the app: %@", need, binList.length ? binList : @"none"];
    else *detail = [NSString stringWithFormat:@"no .param file for it (%lu .param files in the app)", (unsigned long)params.count];
    return NO;
}

// Returns nil on success, otherwise an error message.
NSString *LoadNet(ncnn::Net& net, NSString *root, NSString *marker, NSString *label, BOOL useGPU) {
    (void)useGPU;
#if NCNN_VULKAN
    net.opt.use_vulkan_compute = useGPU;
    if (useGPU) { net.opt.use_fp16_packed = true; net.opt.use_fp16_storage = true; net.opt.use_fp16_arithmetic = false; }
#endif
    NSString *p = nil, *b = nil, *detail = nil;
    if (!FindModel(root, marker, &p, &b, &detail)) return [NSString stringWithFormat:@"%@ not found: %@", label, detail];
    net.register_custom_layer("rife.Warp", RifeWarp_layer_creator);
    if (net.load_param(p.UTF8String) != 0 || net.load_model(b.UTF8String) != 0)
        return [NSString stringWithFormat:@"Could not load %@", label];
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
            msg = LoadNet(_flow, directory, @"in2", @"RIFE v4 model", useGPU);
        } else if (model == RIFEModelKindAnime) {
            msg = LoadNet(_flow, directory, @"input0", @"Anime flownet", useGPU);
            if (!msg) msg = LoadNet(_ctx, directory, @"flow.1", @"Anime contextnet", useGPU);
            if (!msg) msg = LoadNet(_fusion, directory, @"img0", @"Anime fusionnet", useGPU);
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
