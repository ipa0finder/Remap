#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

typedef NS_ENUM(NSInteger, RIFEModelKind) {
    RIFEModelKindV4 = 0,     // single flownet, arbitrary timestep (in0, in1, in2 -> out0)
    RIFEModelKindAnime = 1   // flownet + contextnet + fusionnet, midpoint only (not implemented yet)
};

NS_ASSUME_NONNULL_BEGIN

@interface RIFEInterpolator : NSObject
/// Identifies the (a, b) source-frame pair of the next call. The anime backend reuses its midpoint frames while this stays the same. -1 disables reuse.
@property (nonatomic) int64_t pairKey;
/// v4: run the network at 1/n size (1, 2 or 4) and do the final warp at full size. 1 = full-size network.
@property (nonatomic) NSInteger flowDivisor;
/// anime: midpoint subdivision depth, 1 (faster) or 2 (more accurate).
@property (nonatomic) NSInteger animeDepth;
@property (nonatomic, copy) NSString *lastTiming;   // per-stage seconds of the last anime run (profiling)
/// YES only in a build linked against the Vulkan (GPU) version of ncnn and a usable GPU is present.
+ (BOOL)gpuAvailable;
/// directory must contain flownet.param + flownet.bin (v4).
- (nullable instancetype)initWithModel:(RIFEModelKind)model
                             directory:(NSString *)directory
                                useGPU:(BOOL)useGPU
                                 error:(NSError **)error;
/// All three buffers must be 32BGRA and the same size. Writes the frame at time t (0...1) between a and b into output.
- (BOOL)interpolateFrom:(CVPixelBufferRef)a
                     to:(CVPixelBufferRef)b
                      t:(float)t
                 output:(CVPixelBufferRef)output
                  error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
