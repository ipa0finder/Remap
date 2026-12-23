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
#include <functional>
#include <cmath>
#if NCNN_VULKAN
#if __has_include(<ncnn/gpu.h>)
#include <ncnn/gpu.h>
#else
#include <gpu.h>
#endif
#if __has_include(<ncnn/pipeline.h>)
#include <ncnn/pipeline.h>
#else
#include <pipeline.h>
#endif
#endif

static NSError *RIFEErr(NSString *msg) {
    return [NSError errorWithDomain:@"RIFE" code:1 userInfo:@{NSLocalizedDescriptionKey: msg}];
}

namespace {
// rife.Warp: bilinear backward warp, border clamp. bottom0 = image/feature (c,h,w), bottom1 = flow (>=2 ch, same w,h).
#include <sys/sysctl.h>
#include <cmath>

class RifeWarp : public ncnn::Layer {
public:
    RifeWarp() {
        one_blob_only = false; support_inplace = false;
#if NCNN_VULKAN
        support_vulkan = true;      // without this every warp is copied GPU -> CPU -> GPU
#endif
    }
#if NCNN_VULKAN
    ncnn::Pipeline* pipe = nullptr;     // fp32 buffers (RIFE v4)
    ncnn::Pipeline* pipe16 = nullptr;   // fp16 buffers (anime nets only)
    int create_pipeline(const ncnn::Option& opt) override {
        if (!vkdev || !opt.use_vulkan_compute) return 0;
        static const char src[] = R"(#version 450
layout (local_size_x_id = 233, local_size_y_id = 234, local_size_z_id = 235) in;
layout (binding = 0) readonly buffer I { float a[]; };
layout (binding = 1) readonly buffer F { float f[]; };
layout (binding = 2) writeonly buffer O { float o[]; };
layout (push_constant) uniform P { int w; int h; int c; int istep; int fstep; int ostep; } p;
void main() {
    int x = int(gl_GlobalInvocationID.x), y = int(gl_GlobalInvocationID.y), q = int(gl_GlobalInvocationID.z);
    if (x >= p.w || y >= p.h || q >= p.c) return;
    int i = y * p.w + x;
    float sx = clamp(float(x) + f[i], 0.0, float(p.w - 1));
    float sy = clamp(float(y) + f[p.fstep + i], 0.0, float(p.h - 1));
    int x0 = int(sx), y0 = int(sy), x1 = min(x0 + 1, p.w - 1), y1 = min(y0 + 1, p.h - 1);
    int b = q * p.istep;
    float top = mix(a[b + y0 * p.w + x0], a[b + y0 * p.w + x1], sx - float(x0));
    float bot = mix(a[b + y1 * p.w + x0], a[b + y1 * p.w + x1], sx - float(x0));
    o[q * p.ostep + i] = mix(top, bot, sy - float(y0));
})";
        std::vector<uint32_t> spirv;
        if (ncnn::compile_spirv_module(src, opt, spirv) != 0) return -1;
        pipe = new ncnn::Pipeline(vkdev);
        pipe->set_optimal_local_size_xyz();
        int rc = pipe->create(spirv.data(), spirv.size() * 4, std::vector<ncnn::vk_specialization_type>());
        if (rc != 0 || !opt.use_fp16_storage) return rc;
        // Same warp for half-precision blobs. Failing to build it is not fatal; forward() reports it.
        static const char src16[] = R"(#version 450
#extension GL_EXT_shader_16bit_storage: require
layout (local_size_x_id = 233, local_size_y_id = 234, local_size_z_id = 235) in;
layout (binding = 0) readonly buffer I { float16_t a[]; };
layout (binding = 1) readonly buffer F { float16_t f[]; };
layout (binding = 2) writeonly buffer O { float16_t o[]; };
layout (push_constant) uniform P { int w; int h; int c; int istep; int fstep; int ostep; } p;
void main() {
    int x = int(gl_GlobalInvocationID.x), y = int(gl_GlobalInvocationID.y), q = int(gl_GlobalInvocationID.z);
    if (x >= p.w || y >= p.h || q >= p.c) return;
    int i = y * p.w + x;
    float sx = clamp(float(x) + float(f[i]), 0.0, float(p.w - 1));
    float sy = clamp(float(y) + float(f[p.fstep + i]), 0.0, float(p.h - 1));
    int x0 = int(sx), y0 = int(sy), x1 = min(x0 + 1, p.w - 1), y1 = min(y0 + 1, p.h - 1);
    int b = q * p.istep;
    float top = mix(float(a[b + y0 * p.w + x0]), float(a[b + y0 * p.w + x1]), sx - float(x0));
    float bot = mix(float(a[b + y1 * p.w + x0]), float(a[b + y1 * p.w + x1]), sx - float(x0));
    o[q * p.ostep + i] = float16_t(mix(top, bot, sy - float(y0)));
})";
        std::vector<uint32_t> spirv16;
        if (ncnn::compile_spirv_module(src16, opt, spirv16) != 0) return 0;
        pipe16 = new ncnn::Pipeline(vkdev);
        pipe16->set_optimal_local_size_xyz();
        if (pipe16->create(spirv16.data(), spirv16.size() * 4, std::vector<ncnn::vk_specialization_type>()) != 0) { delete pipe16; pipe16 = nullptr; }
        return 0;
    }
    int destroy_pipeline(const ncnn::Option&) override { delete pipe; pipe = nullptr; delete pipe16; pipe16 = nullptr; return 0; }
    int forward(const std::vector<ncnn::VkMat>& bottoms, std::vector<ncnn::VkMat>& tops, ncnn::VkCompute& cmd, const ncnn::Option& opt) const override {
        const ncnn::VkMat& img = bottoms[0];
        const ncnn::VkMat& flow = bottoms[1];
        ncnn::VkMat& out = tops[0];
        const bool useHalf = img.elemsize == 2u;
        if (useHalf && !pipe16) return -1;
        out.create(img.w, img.h, img.c, useHalf ? (size_t)2u : (size_t)4u, 1, opt.blob_vkallocator);
        if (out.empty()) return -100;
        std::vector<ncnn::VkMat> bindings = { img, flow, out };
        std::vector<ncnn::vk_constant_type> k(6);
        k[0].i = img.w; k[1].i = img.h; k[2].i = img.c;
        k[3].i = (int)img.cstep; k[4].i = (int)flow.cstep; k[5].i = (int)out.cstep;
        cmd.record_pipeline(useHalf ? pipe16 : pipe, bindings, k, out);
        return 0;
    }
#endif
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

// BEGIN_PURE
template <typename F> inline void ParallelRows(int h, F fn) {
#ifdef __APPLE__
    dispatch_apply((size_t)h, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t y) { fn((int)y); });
#else
    for (int y = 0; y < h; y++) fn(y);
#endif
}

// Average f x f blocks (edge-clamped). dst is dw x dh with dw = ceil(sw / f).
inline void BoxDownPlane(const float* src, int sw, int sh, int f, float* dst, int dw, int dh) {
    const float inv = 1.f / (float)(f * f);
    ParallelRows(dh, [=](int y) {
        for (int x = 0; x < dw; x++) {
            float sum = 0.f;
            for (int yy = 0; yy < f; yy++) {
                const int sy = std::min(y * f + yy, sh - 1);
                for (int xx = 0; xx < f; xx++) sum += src[sy * sw + std::min(x * f + xx, sw - 1)];
            }
            dst[y * dw + x] = sum * inv;
        }
    });
}

// Bilinear upsample (half-pixel centers) of the valid sw x sh region of src (row stride = stride), values multiplied by mul.
inline void UpBilinearPlane(const float* src, int stride, int sw, int sh, float* dst, int dw, int dh, float mul) {
    const float rx = (float)sw / (float)dw, ry = (float)sh / (float)dh;
    ParallelRows(dh, [=](int y) {
        const float fy = ((float)y + 0.5f) * ry - 0.5f;
        const int y0 = (int)std::floor(fy);
        const float wy = fy - (float)y0;
        const int ya = std::min(std::max(y0, 0), sh - 1), yb = std::min(std::max(y0 + 1, 0), sh - 1);
        for (int x = 0; x < dw; x++) {
            const float fx = ((float)x + 0.5f) * rx - 0.5f;
            const int x0 = (int)std::floor(fx);
            const float wx = fx - (float)x0;
            const int xa = std::min(std::max(x0, 0), sw - 1), xb = std::min(std::max(x0 + 1, 0), sw - 1);
            const float top = src[ya * stride + xa] * (1.f - wx) + src[ya * stride + xb] * wx;
            const float bot = src[yb * stride + xa] * (1.f - wx) + src[yb * stride + xb] * wx;
            dst[y * dw + x] = mul * (top * (1.f - wy) + bot * wy);
        }
    });
}

// out = warp(s0, flow0) * m + warp(s1, flow1) * (1 - m); backward bilinear warp with border clamp, same as rife.Warp.
inline void WarpBlendPlane(const float* s0, const float* s1, const float* f0x, const float* f0y,
                           const float* f1x, const float* f1y, const float* m, int w, int h, float* out) {
    auto sample = [w, h](const float* s, float px, float py) {
        const float sx = std::min(std::max(px, 0.f), (float)(w - 1));
        const float sy = std::min(std::max(py, 0.f), (float)(h - 1));
        const int x0 = (int)sx, y0 = (int)sy;
        const int x1 = std::min(x0 + 1, w - 1), y1 = std::min(y0 + 1, h - 1);
        const float ax = sx - (float)x0, ay = sy - (float)y0;
        const float top = s[y0 * w + x0] * (1.f - ax) + s[y0 * w + x1] * ax;
        const float bot = s[y1 * w + x0] * (1.f - ax) + s[y1 * w + x1] * ax;
        return top * (1.f - ay) + bot * ay;
    };
    ParallelRows(h, [=](int y) {
        for (int x = 0; x < w; x++) {
            const int i = y * w + x;
            const float a = sample(s0, (float)x + f0x[i], (float)y + f0y[i]);
            const float b = sample(s1, (float)x + f1x[i], (float)y + f1y[i]);
            out[i] = a * m[i] + b * (1.f - m[i]);
        }
    });
}
// END_PURE


ncnn::Mat PrepareFull(CVPixelBufferRef pb) {
    const int w = (int)CVPixelBufferGetWidth(pb), h = (int)CVPixelBufferGetHeight(pb);
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    ncnn::Mat rgb = ncnn::Mat::from_pixels((const unsigned char *)CVPixelBufferGetBaseAddress(pb),
                                           ncnn::Mat::PIXEL_BGRA2RGB, w, h, (int)CVPixelBufferGetBytesPerRow(pb));
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    const float norm[3] = {1 / 255.f, 1 / 255.f, 1 / 255.f};
    rgb.substract_mean_normalize(nullptr, norm);
    return rgb;
}

ncnn::Mat PrepareInput(CVPixelBufferRef pb, int wp, int hp) {
    const int w = (int)CVPixelBufferGetWidth(pb), h = (int)CVPixelBufferGetHeight(pb);
    ncnn::Mat rgb = PrepareFull(pb);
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
        } else if (type == "MemoryData") {      // RIFE 4.25 residual scales: raw float32, no tag
            const size_t n = (size_t)std::max(g(0), 1L) * std::max(g(1), 1L) * std::max(g(11), 1L) * std::max(g(2), 1L);
            total += 4 * n;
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
        // Same folder, same name, only slightly larger than counted: the pair belongs together.
        NSString *pair = [[p stringByDeletingPathExtension] stringByAppendingPathExtension:@"bin"];
        const unsigned long long got = [[fm attributesOfItemAtPath:pair error:nil] fileSize];
        if (e16 > 0 && got >= e16 && got - e16 < 65536) { *paramOut = p; *binOut = pair; return YES; }
    }
    if (need) *detail = [NSString stringWithFormat:@"%@; .bin files in the app: %@", need, binList.length ? binList : @"none"];
    else *detail = [NSString stringWithFormat:@"no .param file for it (%lu .param files in the app)", (unsigned long)params.count];
    return NO;
}

// Returns nil on success, otherwise an error message.
NSString *LoadNet(ncnn::Net& net, NSString *root, NSString *marker, NSString *label, BOOL useGPU, BOOL useHalf = NO) {
    (void)useGPU; (void)useHalf;
    int cores = 0; size_t coresSize = sizeof(cores);     // performance cores only: efficiency cores make every layer wait
    if (sysctlbyname("hw.perflevel0.physicalcpu", &cores, &coresSize, NULL, 0) == 0 && cores > 0) net.opt.num_threads = cores;
#if NCNN_VULKAN
    if (useGPU && ncnn::get_gpu_count() > 0) {
        net.opt.use_vulkan_compute = true;
        net.set_vulkan_device(0);
        // Half precision only for the anime nets; RIFE v4 keeps its fast fp32 path untouched.
        net.opt.use_fp16_packed = useHalf; net.opt.use_fp16_storage = useHalf;
        net.opt.use_fp16_arithmetic = false;
    }
#endif
    NSString *p = nil, *b = nil, *detail = nil;
    if (!FindModel(root, marker, &p, &b, &detail)) return [NSString stringWithFormat:@"%@ not found: %@", label, detail];
    net.register_custom_layer("rife.Warp", RifeWarp_layer_creator);
    if (net.load_param(p.UTF8String) != 0 || net.load_model(b.UTF8String) != 0)
        return [NSString stringWithFormat:@"Could not load %@", label];
    return nil;
}

// Sampled check for NaN / Inf (half-precision overflow on very bright frames shows up this way).
static bool AllFinite(const ncnn::Mat& m) {
    const int n = m.w * m.h;
    for (int q = 0; q < m.c; q++) {
        const float* p = m.channel(q);
        for (int i = 0; i < n; i += 61) if (!std::isfinite(p[i])) return false;
    }
    return true;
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
static double gStage[3];   // seconds spent in flownet / contextnet / fusionnet since the last reset (profiling)
static inline double Now() { return CFAbsoluteTimeGetCurrent(); }

#if NCNN_VULKAN
static ncnn::VkAllocator *gBlobAlloc = nullptr, *gStageAlloc = nullptr;   // persistent pools, kept for the whole run
static ncnn::Layer* gNeg = nullptr;                                       // GPU negate for the flow
static bool gChained = false, gChainFailed = false;

/// The three anime networks recorded into ONE Vulkan command buffer. Flow, context features and fusion stay on the GPU as VkMat;
/// only the two input frames go up and the result comes down.
static bool AnimeMidGPUImpl(ncnn::Net& flowNet, ncnn::Net& ctxNet, ncnn::Net& fusionNet, const ncnn::Mat& a, const ncnn::Mat& b, ncnn::Mat& out) {
    const ncnn::VulkanDevice* vkdev = flowNet.vulkan_device();
    if (gChainFailed || !vkdev || !flowNet.opt.use_vulkan_compute) return false;
    if (!gBlobAlloc) { gBlobAlloc = vkdev->acquire_blob_allocator(); gStageAlloc = vkdev->acquire_staging_allocator(); }
    ncnn::Option opt = flowNet.opt;
    opt.blob_vkallocator = gBlobAlloc; opt.workspace_vkallocator = gBlobAlloc; opt.staging_vkallocator = gStageAlloc;
    if (!gNeg) {
        gNeg = ncnn::create_layer("UnaryOp");
        ncnn::ParamDict pd; pd.set(0, 1);                       // 1 = negate
        gNeg->vkdev = vkdev; gNeg->load_param(pd); gNeg->create_pipeline(opt);
    }
    auto setup = [&](ncnn::Extractor& ex) { ex.set_blob_vkallocator(gBlobAlloc); ex.set_workspace_vkallocator(gBlobAlloc); ex.set_staging_vkallocator(gStageAlloc); };
    double t0 = Now();
    ncnn::VkCompute cmd(vkdev);
    ncnn::VkMat ga, gb, flow, nflow, gout, c0[4], c1[4];
    cmd.record_upload(a, ga, opt); cmd.record_upload(b, gb, opt);
    gStage[0] += Now() - t0; t0 = Now();
    {
        ncnn::Extractor ex = flowNet.create_extractor(); setup(ex);
        ex.input("input0", ga); ex.input("input1", gb);
        if (ex.extract("flow", flow, cmd) != 0) return false;
    }
    if (gNeg->forward(flow, nflow, cmd, opt) != 0) return false;
    const char *names[4] = {"f1", "f2", "f3", "f4"};
    for (int pass = 0; pass < 2; pass++) {
        ncnn::Extractor ex = ctxNet.create_extractor(); setup(ex);
        ex.input("input.1", pass == 0 ? ga : gb); ex.input("flow.1", pass == 0 ? nflow : flow);
        for (int i = 0; i < 4; i++) if (ex.extract(names[i], pass == 0 ? c0[i] : c1[i], cmd) != 0) return false;
    }
    {
        ncnn::Extractor ex = fusionNet.create_extractor(); setup(ex);
        ex.input("img0", ga); ex.input("img1", gb); ex.input("flow", flow);
        const char *in0[4] = {"3", "4", "5", "6"}, *in1[4] = {"7", "8", "9", "10"};
        for (int i = 0; i < 4; i++) { ex.input(in0[i], c0[i]); ex.input(in1[i], c1[i]); }
        if (ex.extract("output", gout, cmd) != 0) return false;
    }
    gStage[1] += Now() - t0; t0 = Now();
    ncnn::Mat o;
    cmd.record_download(gout, o, opt);
    if (cmd.submit_and_wait() != 0) return false;
    ncnn::Option cpu = opt; cpu.use_vulkan_compute = false; cpu.blob_vkallocator = nullptr; cpu.workspace_vkallocator = nullptr; cpu.staging_vkallocator = nullptr;
    if (o.elembits() == 16) { ncnn::Mat o32; ncnn::cast_float16_to_float32(o, o32, cpu); o = o32; }
    if (o.elempack != 1) { ncnn::Mat o1; ncnn::convert_packing(o, o1, 1, cpu); o = o1; }
    out = o;
    gStage[2] += Now() - t0;
    gChained = true;
    return true;
}

static bool AnimeMidGPU(ncnn::Net& f, ncnn::Net& c, ncnn::Net& u, const ncnn::Mat& a, const ncnn::Mat& b, ncnn::Mat& out) {
    if (gChainFailed || !f.vulkan_device() || !f.opt.use_vulkan_compute) return false;
    const bool ok = AnimeMidGPUImpl(f, c, u, a, b, out);
    if (!ok) gChainFailed = true;                              // fall back to the copy-back path for the rest of the run
    return ok;
}
#endif

bool AnimeMid(ncnn::Net& flowNet, ncnn::Net& ctxNet, ncnn::Net& fusionNet,
              const ncnn::Mat& a, const ncnn::Mat& b, ncnn::Mat& out) {
    ncnn::Mat flow;
    double t0 = Now();
    {
        ncnn::Extractor ex = flowNet.create_extractor();
        ex.input("input0", a);
        ex.input("input1", b);
        if (ex.extract("flow", flow) != 0) return false;
    }
    gStage[0] += Now() - t0; t0 = Now();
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
    gStage[1] += Now() - t0; t0 = Now();
    ncnn::Extractor ex = fusionNet.create_extractor();
    ex.input("img0", a);
    ex.input("img1", b);
    ex.input("flow", flow);
    ex.input("3", c0[0]); ex.input("4", c0[1]); ex.input("5", c0[2]); ex.input("6", c0[3]);
    ex.input("7", c1[0]); ex.input("8", c1[1]); ex.input("9", c1[2]); ex.input("10", c1[3]);
    const bool fused = ex.extract("output", out) == 0;
    gStage[2] += Now() - t0;
    return fused;
}

// Grid frame k of K between A and B (k = 1...K-1): the midpoint of its two parents k -/+ lowbit(k), built recursively and cached.
bool AnimeGrid(ncnn::Net& f, ncnn::Net& c, ncnn::Net& u, const ncnn::Mat& A, const ncnn::Mat& B,
               std::vector<ncnn::Mat>& mids, std::vector<char>& have, int k, int K) {
    if (k <= 0 || k >= K || have[k]) return true;
    const int step = k & -k;
    const int lo = k - step, hi = k + step;
    if (!AnimeGrid(f, c, u, A, B, mids, have, lo, K) || !AnimeGrid(f, c, u, A, B, mids, have, hi, K)) return false;
    const ncnn::Mat& x = lo == 0 ? A : mids[lo];
    const ncnn::Mat& y = hi == K ? B : mids[hi];
    bool ok = false;
#if NCNN_VULKAN
    ok = AnimeMidGPU(f, c, u, x, y, mids[k]);
#endif
    if (!ok && !AnimeMid(f, c, u, x, y, mids[k])) return false;
    have[k] = 1;
    return true;
}

// RIFE v4 at reduced cost: run the network on 1/f-size copies, take its final flow + mask, and do the last warp/blend at full size.
// Blob "186" is the 4-channel flow (img0 -> 0,1; img1 -> 2,3) and "191" the sigmoid mask of the last stage of this graph.
bool V4Hybrid(ncnn::Net& net, const ncnn::Mat& full0, const ncnn::Mat& full1, float t, int f, ncnn::Mat& out) {
    const int w = full0.w, h = full0.h;
    const int wl = (w + f - 1) / f, hl = (h + f - 1) / f;
    const int wp = (wl + 31) / 32 * 32, hp = (hl + 31) / 32 * 32;
    ncnn::Mat lo0(wl, hl, 3), lo1(wl, hl, 3);
    for (int q = 0; q < 3; q++) {
        BoxDownPlane(full0.channel(q), w, h, f, lo0.channel(q), wl, hl);
        BoxDownPlane(full1.channel(q), w, h, f, lo1.channel(q), wl, hl);
    }
    ncnn::Mat p0, p1;
    ncnn::copy_make_border(lo0, p0, 0, hp - hl, 0, wp - wl, ncnn::BORDER_REPLICATE, 0.f);
    ncnn::copy_make_border(lo1, p1, 0, hp - hl, 0, wp - wl, ncnn::BORDER_REPLICATE, 0.f);
    ncnn::Mat ts(wp, hp, 1);
    ts.fill(t);
    ncnn::Mat flow, mask;
    {
        ncnn::Extractor ex = net.create_extractor();
        ex.input("in0", p0);
        ex.input("in1", p1);
        ex.input("in2", ts);
        if (ex.extract("186", flow) != 0) return false;
        if (ex.extract("191", mask) != 0) return false;
    }
    if (flow.c < 4 || mask.c < 1 || flow.w != wp || mask.w != wp) return false;
    const float sx = (float)w / (float)wl, sy = (float)h / (float)hl;
    ncnn::Mat fl(w, h, 4), mk(w, h, 1);
    for (int q = 0; q < 4; q++) UpBilinearPlane(flow.channel(q), wp, wl, hl, fl.channel(q), w, h, (q % 2 == 0) ? sx : sy);
    const float lim = 0.25f * (float)std::max(w, h);   // flash frames can produce runaway vectors (stretched lines)
    for (int q = 0; q < 4; q++) { float* v = fl.channel(q); for (int k = 0; k < w * h; k++) v[k] = std::min(std::max(v[k], -lim), lim); }
    UpBilinearPlane(mask.channel(0), wp, wl, hl, mk.channel(0), w, h, 1.f);
    out.create(w, h, 3, (size_t)4u);
    for (int q = 0; q < 3; q++)
        WarpBlendPlane(full0.channel(q), full1.channel(q), fl.channel(0), fl.channel(1), fl.channel(2), fl.channel(3), mk.channel(0), w, h, out.channel(q));
    return true;
}
}

@implementation RIFEInterpolator {
    ncnn::Net _flow;
    ncnn::Net _ctx;
    ncnn::Net _fusion;
    RIFEModelKind _kind;
    int64_t _cacheKey;
    ncnn::Mat _inA, _inB;
    std::vector<ncnn::Mat> _mids;       // frames at k / K between a and b, K = 2^depth, filled on demand
    std::vector<char> _have;
}

+ (BOOL)gpuAvailable {
#if NCNN_VULKAN
    static BOOL ok = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ncnn::create_gpu_instance();
        ok = ncnn::get_gpu_count() > 0;
    });
    return ok;
#else
    return NO;
#endif
}

- (nullable instancetype)initWithModel:(RIFEModelKind)model directory:(NSString *)directory useGPU:(BOOL)useGPU error:(NSError **)error {
    if ((self = [super init])) {
        _kind = model;
        _pairKey = -1;
        _cacheKey = -2;
        _flowDivisor = 1;
        _animeDepth = 2;
        const BOOL gpu = useGPU && [RIFEInterpolator gpuAvailable];
        NSString *msg = nil;
        if (model == RIFEModelKindV4) {
            msg = LoadNet(_flow, directory, @"in2", @"RIFE 4.25 model", gpu);
        } else if (model == RIFEModelKindAnime) {
            msg = LoadNet(_flow, directory, @"input0", @"Anime flownet", gpu, gpu);
            if (!msg) msg = LoadNet(_ctx, directory, @"flow.1", @"Anime contextnet", gpu, gpu);
            if (!msg) msg = LoadNet(_fusion, directory, @"img0", @"Anime fusionnet", gpu, gpu);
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
    const int wp = (w + 127) / 128 * 128, hp = (h + 127) / 128 * 128;
    NSLog(@"RIFE input %dx%d padded %dx%d", w, h, wp, hp);
    ncnn::Mat res;
    bool paddedResult = true;

    if (_kind == RIFEModelKindV4) {
        bool done = false;
        if (_flowDivisor > 1) {
            ncnn::Mat f0 = PrepareFull(a), f1 = PrepareFull(b);
            if (false && V4Hybrid(_flow, f0, f1, t, (int)_flowDivisor, res)) { done = true; paddedResult = false; }
        }
        if (!done) {
            ncnn::Mat in0 = PrepareInput(a, wp, hp), in1 = PrepareInput(b, wp, hp);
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
        }
    } else {
        // Midpoint-only model. Frames sit on a grid of K = 2^depth steps between a and b; each grid frame is the true midpoint of its two
        // parents, computed once per frame pair and reused for every output frame in it. An output time between two grid frames blends only
        // those two neighbours (1/K apart), so there is no visible double image and the time still moves smoothly.
        const int depth = (int)std::min<NSInteger>(std::max<NSInteger>(_animeDepth, 1), 3);
        const int K = 1 << depth;
        const double tStart = Now(); gStage[0] = gStage[1] = gStage[2] = 0;
        // Balanced / Fast: run the anime nets on a smaller copy, then scale the result up.
        const int f = (int)std::max<NSInteger>(_flowDivisor, 1);
        const int wl = w / f, hl = h / f, wa = (wl + 63) / 64 * 64, ha = (hl + 63) / 64 * 64;
        auto prep = [&](CVPixelBufferRef pb) -> ncnn::Mat {
            if (f == 1) return PrepareInput(pb, wp, hp);
            ncnn::Mat full = PrepareFull(pb), lo(wl, hl, 3, (size_t)4u), pad;
            for (int q = 0; q < 3; q++) BoxDownPlane(full.channel(q), w, h, f, lo.channel(q), wl, hl);
            ncnn::copy_make_border(lo, pad, 0, ha - hl, 0, wa - wl, ncnn::BORDER_REPLICATE, 0.f);
            return pad;
        };
        const bool fresh = (_pairKey < 0) || (_pairKey != _cacheKey);
        if (fresh) {
            _cacheKey = _pairKey;
            _inA = prep(a);
            _inB = prep(b);
            _mids.assign(K + 1, ncnn::Mat());
            _have.assign(K + 1, 0);
        } else if ((int)_mids.size() != K + 1) {
            _mids.assign(K + 1, ncnn::Mat());
            _have.assign(K + 1, 0);
        }
        auto at = [&](int k, ncnn::Mat& o) -> bool {
            if (k <= 0) { o = _inA; return true; }
            if (k >= K) { o = _inB; return true; }
            if (!AnimeGrid(_flow, _ctx, _fusion, _inA, _inB, _mids, _have, k, K)) return false;
            o = _mids[k];
            return true;
        };
        const float kf = std::min(std::max(t, 0.f), 1.f) * (float)K;
        const int k0 = (int)std::floor(kf);
        const float wgt = kf - (float)k0;
        bool ok;
        if (wgt < 0.12f) ok = at(k0, res);
        else if (wgt > 0.88f) ok = at(k0 + 1, res);
        else {
            ncnn::Mat m0, m1;
            ok = at(k0, m0) && at(k0 + 1, m1);
            if (ok) LerpMat(m0, m1, wgt, res);
        }
        if (!ok) {
            if (error) *error = RIFEErr(@"RIFE anime inference failed");
            return NO;
        }
        NSString *fmt = @"anime nets: flow %.2fs · context %.2fs · fusion %.2fs · other %.2fs";
#if NCNN_VULKAN
        if (gChained) fmt = @"anime nets (GPU resident): upload %.2fs · record %.2fs · run+download %.2fs · other %.2fs";
#endif
        self.lastTiming = [NSString stringWithFormat:fmt,
                           gStage[0], gStage[1], gStage[2], std::max(Now() - tStart - gStage[0] - gStage[1] - gStage[2], 0.0)];
        if (f > 1) {
            ncnn::Mat up(w, h, 3, (size_t)4u);
            for (int q = 0; q < 3; q++) UpBilinearPlane(res.channel(q), wa, wl, hl, up.channel(q), w, h, 1.f);
            res = up; paddedResult = false;
        }
    }
    if (!AllFinite(res)) { if (error) *error = RIFEErr(@"RIFE produced non-finite pixels (half-precision overflow?)"); return NO; }
    return paddedResult ? WriteOutput(res, w, h, wp, hp, output) : WriteOutput(res, w, h, w, h, output);
}
@end
