#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

typedef NS_ENUM(NSInteger, RIFEModelKind) {
    RIFEModelKindV4 = 0,     // single flownet, arbitrary timestep (in0, in1, in2 -> out0)
    RIFEModelKindAnime = 1   // flownet + contextnet + fusionnet, midpoint only (not implemented yet)
};

NS_ASSUME_NONNULL_BEGIN

@interface RIFEInterpolator : NSObject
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
