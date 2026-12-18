#import <CoreAudio/CoreAudio.h>
#import <Foundation/Foundation.h>

@protocol AudioPipelineDelegate <NSObject>
// Audio callbacks receive two planar float channels.
- (void)audioPipelineDidCaptureLeft:(const float *)left right:(const float *)right frames:(UInt32)frames;
- (void)audioPipelineRenderLeft:(float *)left right:(float *)right frames:(UInt32)frames;

// Called on the main queue with both audio callbacks stopped.
- (void)audioPipelineDidConfigureSampleRate:(double)sampleRate;
- (void)audioPipelineDidFail:(NSString *)message;
@end

@protocol AudioPipeline <NSObject>
- (void)setRenderDelegate:(id<AudioPipelineDelegate>)delegate;
- (void)start;
- (void)shutdown;
@end
