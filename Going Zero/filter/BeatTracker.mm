//
//  BeatTracker.mm
//  Going Zero
//
//  Created by koji on 2023/08/04.
//  Copyright © 2023 kyab. All rights reserved.
//

#import "BeatTracker.h"
#import "DSPBaseline.h"
#import <AudioToolbox/AudioToolbox.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <deque>
#include <limits>
#include <memory>
#include <vector>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdocumentation"
#pragma clang diagnostic ignored "-Wundefined-var-template"
#pragma clang diagnostic ignored "-Wshorten-64-to-32"
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#include <essentia/algorithmfactory.h>
#include <essentia/streaming/algorithms/vectorinput.h>
#include <essentia/scheduler/network.h>
#include <essentia/pool.h>
#include <essentia/streaming/algorithms/poolstorage.h>
#pragma clang diagnostic pop

using namespace essentia;

namespace {
constexpr size_t kAnalysisRate = 44100; // BeatTrackerMultiFeature requires 44.1 kHz.
constexpr size_t kFirstWindow = 3 * kAnalysisRate;
constexpr size_t kSecondWindow = 5 * kAnalysisRate;
constexpr size_t kRollingWindow = 11 * kAnalysisRate;
constexpr size_t kWindowAdvance = 5 * kAnalysisRate;
constexpr size_t kBeatCount = 9;
constexpr float kDefaultBeatDuration = 0.5f;
constexpr char kTickKey[] = "rhythm.ticks";

// A temporarily empty batch marks a pause, not the end of the audio stream.
constexpr OSStatus kNeedMoreAnalysisInput = 'btmp';

struct AnalysisInput {
    float *next;
    size_t remaining;
};

OSStatus supplyAnalysisInput(AudioConverterRef, UInt32 *packets, AudioBufferList *buffers,
                             AudioStreamPacketDescription **, void *context){
    auto &input = *static_cast<AnalysisInput *>(context);
    *packets = static_cast<UInt32>(std::min<size_t>(*packets, input.remaining));
    buffers->mNumberBuffers = 1;
    buffers->mBuffers[0] = {1, *packets * static_cast<UInt32>(sizeof(float)), input.next};
    input.next += *packets;
    input.remaining -= *packets;
    return *packets ? noErr : kNeedMoreAnalysisInput;
}

AudioStreamBasicDescription monoFloatPCM(double rate){
    AudioStreamBasicDescription format{};
    format.mSampleRate = rate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagsNativeFloatPacked;
    format.mBytesPerPacket = sizeof(float);
    format.mFramesPerPacket = 1;
    format.mBytesPerFrame = sizeof(float);
    format.mChannelsPerFrame = 1;
    format.mBitsPerChannel = 32;
    return format;
}
}

@implementation BeatTracker {
    dispatch_queue_t _beatTrackerQueue;
    Pool _pool;
    std::vector<Real> _analysisWindow;
    std::unique_ptr<scheduler::Network> _network;
    AudioConverterRef _converter;

    double _samplingRate;
    UInt64 _currentNativeFrame;
    std::vector<float> _pendingMono;

    // The callback hands off a batch by swapping buffers. The queue releases it
    // and publishes the next batch size by clearing _analysisPending.
    std::atomic<bool> _analysisPending;
    std::vector<float> _analysisBatch;
    size_t _nativeFramesNeeded;
    bool _analysisAvailable;

    std::vector<Real> _analysisAudio;
    size_t _nextWindowSize;
    UInt64 _windowStartFrame;
    std::deque<double> _recentTicks;
    double _previousTickSec;

    std::atomic<double> _currentSec;
    std::atomic<double> _lastBeatSec;
    std::atomic<float> _beatDuration;
    std::atomic<unsigned> _flipped;
}

-(instancetype)init{
    self = [super init];
    if (!self){
        return nil;
    }

    static dispatch_once_t initToken;
    dispatch_once(&initToken, ^{
        if (!essentia::isInitialized()){
            essentia::init();
        }
    });

    _beatTrackerQueue = dispatch_queue_create("beatTrackerQueue", DISPATCH_QUEUE_SERIAL);
    _analysisWindow.reserve(kRollingWindow);
    auto *input = new streaming::VectorInput<Real>;
    input->setVector(&_analysisWindow);
    auto *tracker = streaming::AlgorithmFactory::instance().create("BeatTrackerMultiFeature");
    *input >> tracker->input("signal");
    tracker->output("ticks") >> PC(_pool, kTickKey);
    tracker->output("confidence") >> streaming::NOWHERE;
    _network = std::make_unique<scheduler::Network>(input);
    _network->runPrepare();

    [self setSamplingRate:DSPBaselineSampleRate];
    return self;
}

-(void)dealloc{
    if (_converter){
        AudioConverterDispose(_converter);
    }
}

-(void)setSamplingRate:(double)samplingRate{
    if (!std::isfinite(samplingRate) || samplingRate <= 0.0){
        samplingRate = DSPBaselineSampleRate;
    }

    // The callback is stopped. Drain queued work before resetting the timeline so
    // no job from the old pipeline can publish into the new one.
    dispatch_sync(_beatTrackerQueue, ^{
        _samplingRate = samplingRate;
        _currentNativeFrame = 0;
        _pendingMono.clear();
        _analysisBatch.clear();
        const auto capacity = static_cast<size_t>(std::ceil(20 * samplingRate));
        _pendingMono.reserve(capacity);
        _analysisBatch.reserve(capacity);
        _analysisPending.store(false, std::memory_order_relaxed);

        if (_converter){
            AudioConverterDispose(_converter);
            _converter = nullptr;
        }
        _analysisAvailable = true;
        if (samplingRate != kAnalysisRate){
            const auto from = monoFloatPCM(samplingRate);
            const auto to = monoFloatPCM(kAnalysisRate);
            OSStatus status = AudioConverterNew(&from, &to, &_converter);
            if (status == noErr){
                // Normal priming reads ahead rather than shifting the output timeline.
                const UInt32 prime = kConverterPrimeMethod_Normal;
                status = AudioConverterSetProperty(_converter, kAudioConverterPrimeMethod, sizeof(prime), &prime);
            }
            if (status != noErr){
                NSLog(@"BeatTracker could not configure the sample rate converter: %d", status);
                _analysisAvailable = false;
            }
        }

        _analysisAudio.clear();
        _analysisWindow.clear();
        _network->reset();
        _pool.remove(kTickKey);
        _nextWindowSize = kFirstWindow;
        _nativeFramesNeeded = static_cast<size_t>(std::ceil(3 * samplingRate));
        _windowStartFrame = 0;
        _recentTicks.clear();
        _previousTickSec = 0.0;
        _currentSec.store(0.0, std::memory_order_relaxed);
        _lastBeatSec.store(std::numeric_limits<double>::quiet_NaN(), std::memory_order_relaxed);
        _beatDuration.store(kDefaultBeatDuration, std::memory_order_relaxed);
        _flipped.store(0, std::memory_order_relaxed);
    });
}

-(float)beatDurationSec{
    return _beatDuration.load(std::memory_order_relaxed);
}

-(float)BPM{
    return 60.0f / [self beatDurationSec];
}

-(Boolean)offBeat{
    return _flipped.load(std::memory_order_relaxed) != 0;
}

-(void)flipOffBeat{
    _flipped.fetch_xor(1, std::memory_order_relaxed);
}

-(double)elapsedBeatSecWithDuration:(double)duration{
    double lastBeat = _lastBeatSec.load(std::memory_order_acquire);
    if (!std::isfinite(lastBeat)){
        return 0.0;
    }
    if ([self offBeat]){
        lastBeat -= duration / 2.0;
    }
    const double phase = std::fmod(_currentSec.load(std::memory_order_relaxed) - lastBeat, duration);
    return phase < 0.0 ? phase + duration : phase;
}

-(float)pastBeatRelativeSec{
    return static_cast<float>(-[self elapsedBeatSecWithDuration:[self beatDurationSec]]);
}

-(float)estimatedNextBeatRelativeSec{
    const double duration = [self beatDurationSec];
    const double elapsed = [self elapsedBeatSecWithDuration:duration];
    return elapsed == 0.0 ? 0.0f : static_cast<float>(duration - elapsed);
}

-(BOOL)appendAnalysisBatch{
    if (!_converter){
        _analysisAudio.insert(_analysisAudio.end(), _analysisBatch.begin(), _analysisBatch.end());
        return YES;
    }

    // Keep the converter continuous across batches and overlapping windows.
    // Normal priming waits for future input but puts frame zero at the input origin.
    std::array<float, 4096> output;
    AnalysisInput input{_analysisBatch.data(), _analysisBatch.size()};
    for (;;){
        UInt32 frames = output.size();
        AudioBufferList buffers = {1, {{1, sizeof(output), output.data()}}};
        OSStatus status = AudioConverterFillComplexBuffer(_converter, supplyAnalysisInput,
                                                          &input, &frames, &buffers, nullptr);
        if (status != noErr && status != kNeedMoreAnalysisInput){
            NSLog(@"BeatTracker sample rate conversion failed: %d", status);
            return NO;
        }
        _analysisAudio.insert(_analysisAudio.end(), output.begin(), output.begin() + frames);
        if (status == kNeedMoreAnalysisInput){
            return YES;
        }
        if (!frames){
            NSLog(@"BeatTracker sample rate conversion made no progress");
            return NO;
        }
    }
}

-(void)analyzeWindow{
    const bool rolling = _nextWindowSize == kRollingWindow;
    _analysisWindow.assign(_analysisAudio.begin(), _analysisAudio.begin() + _nextWindowSize);
    while (_network->runStep()){
    }

    if (_nextWindowSize == kSecondWindow){
        _recentTicks.clear();
    }
    if (_pool.contains<std::vector<Real>>(kTickKey)){
        const double startSec = static_cast<double>(_windowStartFrame) / kAnalysisRate;
        const double firstTick = rolling ? 5.0 : 0.0;
        const double endTick = rolling ? 10.0 : static_cast<double>(_nextWindowSize) / kAnalysisRate;
        // The middle five seconds of each rolling window are contiguous and do
        // not overlap. Keep the remaining audio as context for the next window.
        for (Real tick : _pool.value<std::vector<Real>>(kTickKey)){
            if (tick >= firstTick && tick < endTick){
                const double tickSec = startSec + tick;
                if (_recentTicks.empty() || tickSec > _recentTicks.back()){
                    _recentTicks.push_back(tickSec);
                    if (_recentTicks.size() > kBeatCount){
                        _recentTicks.pop_front();
                    }
                }
            }
        }
    }
    _network->reset();
    _pool.remove(kTickKey);

    float duration = kDefaultBeatDuration;
    const double lastTick = _recentTicks.empty() ? std::numeric_limits<double>::quiet_NaN() : _recentTicks.back();
    if (_recentTicks.size() == kBeatCount){
        duration = static_cast<float>((lastTick - _recentTicks.front()) / (kBeatCount - 1));
        if (std::abs(duration - [self beatDurationSec]) > 0.1f){
            _flipped.store(0, std::memory_order_relaxed);
        }else{
            const double phase = std::abs(std::remainder(lastTick - _previousTickSec, duration)) / duration;
            if (phase >= 0.4){
                [self flipOffBeat];
            }
        }
        _previousTickSec = lastTick;
    }
    _beatDuration.store(duration, std::memory_order_relaxed);
    _lastBeatSec.store(lastTick, std::memory_order_release);

    if (rolling){
        _analysisAudio.erase(_analysisAudio.begin(), _analysisAudio.begin() + kWindowAdvance);
        _windowStartFrame += kWindowAdvance;
    }else{
        _nextWindowSize = _nextWindowSize == kFirstWindow ? kSecondWindow : kRollingWindow;
    }
}

-(void)analyzeBatch{
    _analysisAvailable = [self appendAnalysisBatch];
    _analysisBatch.clear();
    if (_analysisAvailable){
        while (_analysisAudio.size() >= _nextWindowSize){
            [self analyzeWindow];
        }

        // Base the next handoff on actual output, not on how many native frames
        // should have converted. Any sinc lookahead is made up with more input.
        const size_t missingFrames = _nextWindowSize - _analysisAudio.size();
        _nativeFramesNeeded = static_cast<size_t>(std::ceil(missingFrames * _samplingRate / kAnalysisRate));
    }
    _analysisPending.store(false, std::memory_order_release);
}

-(void)processLeft:(float *)leftBuf right:(float *)rightBuf samples:(UInt32)numSamples{
    _currentNativeFrame += numSamples;
    _currentSec.store(_currentNativeFrame / _samplingRate, std::memory_order_relaxed);

    const bool analysisPending = _analysisPending.load(std::memory_order_acquire);
    if (!analysisPending && !_analysisAvailable){
        _pendingMono.clear();
        return;
    }
    for (UInt32 i = 0; i < numSamples; ++i){
        _pendingMono.push_back((leftBuf[i] + rightBuf[i]) * 0.5f);
    }
    if (!analysisPending && _pendingMono.size() >= _nativeFramesNeeded){
        _pendingMono.swap(_analysisBatch);
        _analysisPending.store(true, std::memory_order_relaxed);
        dispatch_async(_beatTrackerQueue, ^{
            [self analyzeBatch];
        });
    }
}

@end
