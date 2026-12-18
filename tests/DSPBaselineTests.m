// Standalone macOS test, from the repository root:
// xcrun clang -fobjc-arc -fsanitize=address -framework Foundation -lc++ -I"Going Zero" \
//   -I"Going Zero/signalsmith-stretch" \
//   tests/DSPBaselineTests.m "Going Zero/RingBuffer.m" \
//   "Going Zero"/filter/{AutoLooper,BeatLookup,BitCrusher,Flanger,Looper,LPF_IIR,MiniFader,QuickCue,Sampler,SimpleReverb}.m \
//   "Going Zero/filter/TimePitch.mm" \
//   -o /tmp/going-zero-dsp-test && /tmp/going-zero-dsp-test

#import "../Going Zero/RingBuffer.h"
#import "../Going Zero/filter/AutoLooper.h"
#import "../Going Zero/filter/BeatLookup.h"
#import "../Going Zero/filter/BitCrusher.h"
#import "../Going Zero/filter/Flanger.h"
#import "../Going Zero/filter/Looper.h"
#import "../Going Zero/filter/LPF_IIR.h"
#import "../Going Zero/filter/MiniFader.h"
#import "../Going Zero/filter/QuickCue.h"
#import "../Going Zero/filter/Sampler.h"
#import "../Going Zero/filter/SimpleReverb.h"
#include <assert.h>
#include <math.h>

// Supply a short but valid beat so one callback crosses several loop boundaries.
@interface TestBeatClock : NSObject
@end
@implementation TestBeatClock
-(float)beatDurationSec { return 0.1f; }
-(float)pastBeatRelativeSec { return 0.0f; }
@end

static void checkRing(void) {
    RingBuffer *ring = [RingBuffer new];
    assert([ring frames] >= 30 * DSPBaselineSampleRate);
    [ring setMinOffset:0];
    UInt32 end = [ring frames] - 2;
    [ring advanceWritePtrSample:end];
    float *left = [ring writePtrLeft];
    float *right = [ring writePtrRight];
    const float l[] = {1, 2, 3, 4};
    const float r[] = {-4, -3, -2, -1};
    memcpy(left, l, sizeof(l));
    memcpy(right, r, sizeof(r));
    [ring advanceWritePtrSample:4];
    [ring setPlayFrame:end];
    [ring setCustomPtr0Sample:1];
    [ring setSamplingRate:44100.0];
    [ring setSamplingRate:96000.0];
    assert([ring recordFrame] == 2);
    assert([ring playFrame] == end);
    assert([ring customPtr0Left][0] == 4);
    assert([ring customPtr0Right][0] == -1);
    assert([ring readPtrLeft] == left && [ring readPtrRight] == right);
    assert(memcmp(left, l, sizeof(l)) == 0 && memcmp(right, r, sizeof(r)) == 0);
}

static void checkFadeAndCrusher(void) {
    MiniFaderIn *fader = [MiniFaderIn new];
    float left[55], right[55];
    for (int i = 0; i < 55; i++) left[i] = right[i] = 1.0f;
    [fader startFadeIn];
    [fader processLeft:left right:right samples:19];
    [fader setSamplingRate:96000.0];
    [fader processLeft:left + 19 right:right + 19 samples:36];
    assert(FADE_SAMPLE_NUM == 54);
    assert(left[0] == 0.0f && right[19] == 19.0f / 54 && left[54] == 1.0f);

    BitCrusher *whole = [BitCrusher new], *sliced = [BitCrusher new];
    [whole setActive:YES];
    [sliced setActive:YES];
    float copyL[55], copyR[55];
    for (int i = 0; i < 55; i++) {
        copyL[i] = left[i] = i / 16.0f;
        copyR[i] = right[i] = -i / 16.0f;
    }
    [whole processLeft:left right:right samples:55];
    [sliced processLeft:copyL right:copyR samples:7];
    [sliced setSamplingRate:44100.0];
    [sliced processLeft:copyL + 7 right:copyR + 7 samples:48];
    assert(memcmp(left, copyL, sizeof(left)) == 0);
    assert(memcmp(right, copyR, sizeof(right)) == 0);
    assert(left[8] == 0.0f && left[9] == 9.0f / 16.0f);
}

static void checkReverb(void) {
    SimpleReverb *reverb = [SimpleReverb new];
    [reverb setBypass:NO];
    [reverb setSamplingRate:44100.0];
    const UInt32 delay = DSPBaselineFrames(8000);
    assert(delay == 8707);
    float left[DSPMaxCallbackFrames], right[DSPMaxCallbackFrames];
    for (UInt32 start = 0; start <= delay; start += DSPMaxCallbackFrames) {
        memset(left, 0, sizeof(left));
        memset(right, 0, sizeof(right));
        if (start == 0) {
            left[0] = 1;
            right[0] = -1;
        }
        [reverb processLeft:left right:right samples:DSPMaxCallbackFrames];
        for (UInt32 i = 0; i < DSPMaxCallbackFrames; i++) {
            float value = start + i == 0 ? 1.0f : start + i == delay ? 0.7f : 0.0f;
            assert(left[i] == value && right[i] == -value);
        }
    }
}

static void checkFlanger(void) {
    Flanger *flanger = [Flanger new];
    [flanger setBypass:NO];
    [flanger setFreq:0.0f];
    [flanger setSamplingRate:44100.0];
    float left[128] = {1.0f}, right[128] = {-1.0f};
    [flanger processLeft:left right:right samples:128];
    assert(left[95] == 0.0f && left[96] == 1.0f && left[97] == 0.0f);
    assert(right[96] == -1.0f);
}

static double measureLowPass(float cutoff, double tone) {
    LPF_IIR *filter = [LPF_IIR new];
    [filter setCutOffFrequency:cutoff];
    enum { Block = 32 };
    float left[Block], right[Block];
    double inputPower = 0.0, outputPower = 0.0;
    for (UInt32 start = 0; start < DSPBaselineSampleRate; start += Block) {
        for (UInt32 i = 0; i < Block; ++i) {
            left[i] = sin(2 * M_PI * tone * (start + i) / DSPBaselineSampleRate);
            right[i] = -left[i];
            if (start >= DSPBaselineSampleRate / 2) inputPower += left[i] * left[i];
        }
        [filter processFromLeft:left right:right samples:Block];
        if (start >= DSPBaselineSampleRate / 2) {
            for (UInt32 i = 0; i < Block; ++i) outputPower += left[i] * left[i];
        }
    }
    return sqrt(outputPower / inputPower);
}

static void checkFilterFrequency(void) {
    const double cutoff = 1800.0;
    const double tones[] = {500.0, cutoff, 5000.0};
    for (size_t i = 0; i < sizeof(tones) / sizeof(tones[0]); ++i) {
        const double tone = tones[i];
        const double ratio = tan(M_PI * tone / DSPLegacySampleRate) / tan(M_PI * cutoff / DSPLegacySampleRate);
        const double legacyGain = 1.0 / hypot(1.0 - ratio * ratio, ratio / 5.0);
        assert(fabs(measureLowPass(cutoff, tone) - legacyGain) < 0.02);
    }
}

static void checkLoopAndCue(void) {
    Looper *loop = [Looper new];
    float left[] = {1, 2, 3, 4};
    float right[] = {-1, -2, -3, -4};
    [loop markStart];
    [loop processLeft:left right:right samples:4];
    [loop markEnd];
    [loop processLeft:left right:right samples:1];
    [loop setSamplingRate:44100.0];
    [loop processLeft:left right:right samples:4];
    assert(left[0] == 2 && left[1] == 3 && left[2] == 4 && left[3] == 1);
    assert(right[0] == -2 && right[1] == -3 && right[2] == -4 && right[3] == -1);

    QuickCue *cue = [QuickCue new];
    [cue mark:0];
    [cue processLeft:left right:right samples:4];
    [cue setSamplingRate:96000.0];
    assert([cue state:0] == QUICKCUE_STATE_MARKED);
    [cue play:0];
    [cue processLeft:left right:right samples:4];
    assert(left[1] == 3.0f * (1.0f / FADE_SAMPLE_NUM));
}

static void checkFullCallback(void) {
    float left[DSPMaxCallbackFrames] = {0}, right[DSPMaxCallbackFrames] = {0};
    Sampler *sampler = [Sampler new];
    [sampler startRecord:0];
    left[123] = 0.75f;
    right[123] = -0.5f;
    [sampler processLeft:left right:right samples:DSPMaxCallbackFrames];
    [sampler stopRecord:0];
    [sampler setSamplingRate:96000.0];
    [sampler play:0];
    memset(left, 0, sizeof(left));
    memset(right, 0, sizeof(right));
    [sampler processLeft:left right:right samples:DSPMaxCallbackFrames];
    assert(left[123] == 0.75f && right[123] == -0.5f);

    AutoLooper *loop = [AutoLooper new];
    TestBeatClock *clock = [TestBeatClock new];
    [loop setBeatTracker:(BeatTracker *)(id)clock];
    [loop startQuantizedBounceLoopSixteenth];
    for (UInt32 i = 0; i < DSPMaxCallbackFrames; i++) left[i] = right[i] = 1.0f;
    [loop processLeft:left right:right samples:DSPMaxCallbackFrames];
    assert([loop isLooping]);
    assert(left[0] == 1.0f && left[300] == 0.0f && left[900] == 0.0f);

    BeatLookup *lookup = [BeatLookup new];
    [lookup setBeatTracker:(BeatTracker *)(id)clock];
    [lookup setFineGrained:YES];
    [lookup setBarStart];
    assert([lookup barFrameNum] == 19200);
    [lookup beginBeatJuggling:0];
    [lookup processLeft:left right:right samples:600];
    [lookup processLeft:left right:right samples:579];
    [lookup setSamplingRate:96000.0];
    [lookup processLeft:left right:right samples:DSPMaxCallbackFrames];
    assert([lookup beatJugglingContext].currentFrameInRegion == 1003);
    [lookup beginPitchShifting];
    assert([lookup state] == BL_STATE_PITCHSHIFTING);
    [lookup endPitchShifting];
    assert([lookup state] == BL_STATE_STORING);
}

int main(void) {
    @autoreleasepool {
        checkRing();
        checkFadeAndCrusher();
        checkReverb();
        checkFlanger();
        checkFilterFrequency();
        checkLoopAndCue();
        checkFullCallback();
    }
    return 0;
}
