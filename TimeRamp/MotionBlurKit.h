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
/// Flow-based in-between frame (Flowframes' optical-flow mode): a and b are 32BGRA of the same size, flowAB is Vision flow a->b and
/// flowBA is b->a (float32 pairs, any size, same sign convention). t is the position between a and b (0...1).
/// Each pixel is pulled from both neighbours along the flow; where the two disagree (occlusion, bad flow) the nearer frame wins.
/// smooth (0...1): how hard flow that only differs by noise is pulled onto the camera move. edge (0...1): how strictly mismatched pixels fall back to the nearer frame.
+ (BOOL)interpolate:(CVPixelBufferRef)a b:(CVPixelBufferRef)b flowAB:(CVPixelBufferRef)flowAB flowBA:(CVPixelBufferRef)flowBA
               sign:(float)sign t:(float)t smooth:(float)smooth edge:(float)edge output:(CVPixelBufferRef)output;

/// Share of pixels (0...1) of the last interpolate call that failed the forward-backward flow check and were pulled from one frame only.
+ (float)lastOcclusionRatio;

/// The camera move hidden in a flow field: median vector in flow-grid pixels, and the share of vectors that agree with it (1 = a rigid pan).
+ (BOOL)globalMotion:(CVPixelBufferRef)flow x:(float *)gx y:(float *)gy coverage:(float *)coverage;
@end

NS_ASSUME_NONNULL_END
