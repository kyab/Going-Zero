// Standalone macOS test using the development dependencies of the app:
// xcrun clang++ -std=c++20 -fobjc-arc -D_LIBCPP_ENABLE_CXX17_REMOVED_UNARY_BINARY_FUNCTION \
//   -I/usr/local/include -I"$(brew --prefix)/include" -L/usr/local/lib -L"$(brew --prefix)/lib" \
//   -I"$(brew --prefix eigen)/include/eigen3" \
//   -framework Foundation -framework AudioToolbox \
//   tests/BeatTrackerTimingTests.mm "Going Zero/filter/BeatTracker.mm" \
//   -lessentia -lsamplerate -lfftw3f -lyaml -ltag -o /tmp/beat-tracker-test
// /tmp/beat-tracker-test

#import "../Going Zero/filter/BeatTracker.h"
#import <objc/runtime.h>

#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdio>
#include <numbers>
#include <vector>

@interface BeatTracker (Test)
-(void)analyzeWindow;
@end

@interface ObservedBeatTracker : BeatTracker
@property NSUInteger windowsAnalyzed;
@end

@implementation ObservedBeatTracker
-(void)analyzeWindow{
    [super analyzeWindow];
    ++self.windowsAnalyzed;
}
@end

static void drain(BeatTracker *tracker){
    // Wait deterministically for background work without exposing a test API.
    Ivar ivar = class_getInstanceVariable(BeatTracker.class, "_beatTrackerQueue");
    assert(ivar);
    auto queue = (dispatch_queue_t)object_getIvar(tracker, ivar);
    assert(queue);
    dispatch_sync(queue, ^{});
}

static std::vector<float> makeClickTrack(int rate, double length){
    auto frame = [rate](double seconds){ return static_cast<size_t>(std::lround(seconds * rate)); };
    std::vector<float> clickTrack(frame(length));
    for (double t = 0.15; t + 0.03 < length; t += 0.6){
        const auto start = frame(t);
        for (size_t j = 0; j < frame(0.03); ++j){
            const double seconds = static_cast<double>(j) / rate;
            clickTrack[start + j] = static_cast<float>(
                std::exp(-130.0 * seconds) * std::cos(2.0 * std::numbers::pi * 1000.0 * seconds));
        }
    }
    return clickTrack;
}

static double verifyRate(ObservedBeatTracker *tracker, int rate){
    auto clickTrack = makeClickTrack(rate, 16.5);
    auto frame = [rate](double seconds){ return static_cast<size_t>(std::lround(seconds * rate)); };
    size_t cursor = 0;
    const auto feedUntil = [&](double seconds){
        while (cursor < frame(seconds)){
            const size_t count = std::min<size_t>(997, frame(seconds) - cursor);
            float *samples = clickTrack.data() + cursor;
            [tracker processLeft:samples right:samples samples:static_cast<UInt32>(count)];
            cursor += count;
            drain(tracker);
        }
    };

    feedUntil(2.98);
    assert(tracker.windowsAnalyzed == 0);
    feedUntil(3.0);
    assert(tracker.windowsAnalyzed == (rate == 44100 ? 1u : 0u));
    feedUntil(3.03);
    assert(tracker.windowsAnalyzed == 1);
    feedUntil(5.03);
    assert(tracker.windowsAnalyzed == 2);
    feedUntil(11.03);
    assert(tracker.windowsAnalyzed == 3);
    feedUntil(16.23);
    assert(tracker.windowsAnalyzed == 4);

    const double bpm = [tracker BPM];
    const double period = [tracker beatDurationSec];
    const double past = [tracker pastBeatRelativeSec];
    const double next = [tracker estimatedNextBeatRelativeSec];
    std::printf("%d Hz: %.3f BPM, previous %.4f s, next %.4f s\n", rate, bpm, past, next);
    assert(std::abs(bpm - 100.0) < 3.0);
    assert(std::abs(next - past - period) < 0.00001);
    feedUntil(16.30);
    const double phaseChange = past - [tracker pastBeatRelativeSec];
    assert(std::abs(std::remainder(phaseChange - 0.07, period)) < 0.00001);
    return past;
}

int main(){
    @autoreleasepool {
        ObservedBeatTracker *tracker = [ObservedBeatTracker new];
        const double defaultPhase = verifyRate(tracker, 48000);
        for (int rate : {48000, 44100, 96000, 32000}){
            if (![tracker offBeat]){
                [tracker flipOffBeat];
            }
            [tracker setSamplingRate:rate];
            assert([tracker BPM] == 120.0f);
            assert([tracker pastBeatRelativeSec] == 0.0f);
            assert([tracker estimatedNextBeatRelativeSec] == 0.0f);
            assert(![tracker offBeat]);
            tracker.windowsAnalyzed = 0;
            const double past = verifyRate(tracker, rate);
            assert(std::abs(std::remainder(past - defaultPhase, [tracker beatDurationSec])) < 0.05);
        }

        [tracker setSamplingRate:44100.0];
        tracker.windowsAnalyzed = 0;
        auto oldAudio = makeClickTrack(44100, 3.0);
        [tracker processLeft:oldAudio.data() right:oldAudio.data() samples:static_cast<UInt32>(oldAudio.size())];
        [tracker setSamplingRate:48000.0];
        drain(tracker);
        assert(tracker.windowsAnalyzed == 1);
        assert([tracker BPM] == 120.0f);
        assert([tracker pastBeatRelativeSec] == 0.0f);
        assert([tracker estimatedNextBeatRelativeSec] == 0.0f);
    }
}
