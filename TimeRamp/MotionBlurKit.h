#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

/// Optical-flow motion blur: every pixel is smeared along its own motion vector.
@interface MotionBlurKit : NSObject
/// Vision's flow direction convention is checked at runtime: returns +1 if flow points from frame a toward frame b, else -1.
+ (float)flowSignFromA:(CVPixelBufferRef)a b:(CVPixelBufferRef)b flow:(CVPixelBufferRef)flow;
/// src and output are 32BGRA of the same size; flow is two-component float32 (x, y per pixel, any size).
/// span = how many source frames of motion the shutter covers; the smear runs from s0 to s1 (in units of span) along the vector.
+ (BOOL)blur:(CVPixelBufferRef)src flow:(CVPixelBufferRef)flow sign:(float)sign span:(float)span
        from:(float)s0 to:(float)s1 output:(CVPixelBufferRef)output;
@end

NS_ASSUME_NONNULL_END
