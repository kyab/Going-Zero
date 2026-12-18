#import "../Going Zero/CATAudioEngine.m"
#import <assert.h>

@interface CaptureProbe : NSObject <AudioPipelineDelegate>
@property UInt32 frames;
@property UInt32 calls;
@property BOOL mono;
@property Float32 bias;
@end

@implementation CaptureProbe
- (void)audioPipelineDidCaptureLeft:(const float *)left right:(const float *)right frames:(UInt32)frames{
    ++_calls;
    for (UInt32 i = 0; i < frames; ++i){
        Float32 sample = (Float32)(_frames + i) + _bias;
        assert(left[i] == sample);
        assert(right[i] == (_mono ? sample : -sample));
    }
    _frames += frames;
}
- (void)audioPipelineRenderLeft:(float *)left right:(float *)right frames:(UInt32)frames{}
- (void)audioPipelineDidConfigureSampleRate:(double)sampleRate{}
- (void)audioPipelineDidFail:(NSString *)message{ assert(NO); }
@end

int main(void){
    @autoreleasepool {
        enum { Frames = 769 };
        Float32 interleaved[Frames * 2];
        Float32 left[Frames], right[Frames];
        for (UInt32 i = 0; i < Frames; ++i){
            left[i] = interleaved[2 * i] = 1000 + (Float32)i;
            right[i] = interleaved[2 * i + 1] = -left[i];
        }

        CaptureProbe *probe = [[CaptureProbe alloc] init];
        probe.bias = 1000;
        AudioStreamBasicDescription format = { .mChannelsPerFrame = 2 };
        AudioBufferList stereo = { .mNumberBuffers = 1, .mBuffers = {{ 2, sizeof(interleaved), interleaved }} };
        assert(ForwardTapInput(&stereo, &format, probe) == noErr);
        assert(probe.frames == Frames && probe.calls == 4);

        // A leading subdevice buffer is not part of the tap. The shorter tap channel bounds the copy.
        struct {
            AudioBufferList list;
            AudioBuffer channels[2];
        } planar = { .list = { .mNumberBuffers = 3, .mBuffers = {{ 1, 0, NULL }} },
                     .channels = {{ 1, sizeof(left), left }, { 1, sizeof(right) - sizeof(Float32), right }} };
        format.mFormatFlags = kAudioFormatFlagIsNonInterleaved;
        probe.frames = 0;
        probe.calls = 0;
        assert(ForwardTapInput(&planar.list, &format, probe) == noErr);
        assert(probe.frames == Frames - 1 && probe.calls == 1);
        assert(ForwardTapInput(&stereo, &format, probe) == kAudio_ParamError);

        AudioBufferList mono = { .mNumberBuffers = 1, .mBuffers = {{ 1, sizeof(left), left }} };
        format.mChannelsPerFrame = 1;
        format.mFormatFlags = 0;
        probe.mono = YES;
        probe.frames = 0;
        assert(ForwardTapInput(&mono, &format, probe) == noErr);
        assert(probe.frames == Frames);
    }
    return 0;
}
