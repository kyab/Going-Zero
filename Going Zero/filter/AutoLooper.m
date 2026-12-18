//
//  AutoLooper.m
//  Going Zero
//
//  Created by yoshioka on 2024/05/01.
//  Copyright © 2024 kyab. All rights reserved.
//

#import "AutoLooper.h"

#define AUTOLOOPER_STATE_NONE       0
#define AUTOLOOPER_STATE_LOOPING    1

@implementation AutoLooper

-(void)setSamplingRate:(double)samplingRate{}

-(id)init{
    self = [super init];
    _ring = [[RingBuffer alloc] init];
    [_ring setMinOffset:0];
    _state = AUTOLOOPER_STATE_NONE;

    _isAutoLoop = NO;
    _baseDivider = 1;
    _divider = _baseDivider;
    _miniFaderIn = [[MiniFaderIn alloc] init];
    return self;
}

-(void)setBeatTracker:(BeatTracker *)beatTracker{
    _beatTracker = beatTracker;
}

-(void)processLeft:(float *)leftBuf right:(float *)rightBuf samples:(UInt32)numSamples{
    
    switch (_state){
        case AUTOLOOPER_STATE_NONE:
        {
            float *dstL = [_ring writePtrLeft];
            float *dstR = [_ring writePtrRight];
            memcpy(dstL, leftBuf, numSamples * sizeof(float));
            memcpy(dstR, rightBuf, numSamples * sizeof(float));
            [_ring advanceWritePtrSample:numSamples];
            [_miniFaderIn processLeft:leftBuf right:rightBuf samples:numSamples];
        }
            break;
        case AUTOLOOPER_STATE_LOOPING:
        {
            float *dstL = [_ring writePtrLeft];
            float *dstR = [_ring writePtrRight];
            memcpy(dstL, leftBuf, numSamples * sizeof(float));
            memcpy(dstR, rightBuf, numSamples * sizeof(float));
            [_ring advanceWritePtrSample:numSamples];
            
            // A callback can cross more than one short loop boundary.
            UInt32 offset = 0;
            while (offset < numSamples){
                SInt32 available = (SInt32)_loopLengthFrame - _currentFrameInLoop;
                UInt32 count = MIN(numSamples - offset, (UInt32)MAX(0, available));
                float *srcL = [_ring readPtrLeft];
                float *srcR = [_ring readPtrRight];
                memcpy(leftBuf + offset, srcL, count * sizeof(float));
                memcpy(rightBuf + offset, srcR, count * sizeof(float));
                [_ring advanceReadPtrSample:count];
                _currentFrameInLoop += count;
                if (offset > 0 || offset + count == numSamples){
                    [_miniFaderIn processLeft:leftBuf + offset right:rightBuf + offset samples:count];
                }
                if (offset + count == numSamples){
                    break;
                }

                [_miniFaderOut startFadeOutWithSampleNum:count];
                [_miniFaderOut processLeft:leftBuf + offset right:rightBuf + offset samples:count];
                offset += count;

                // Jump back to loop start
                [_ring advanceReadPtrSample:-_loopLengthFrame];
                _currentFrameInLoop = 0;
                [_miniFaderIn startFadeIn];
                if (_isAutoLoop){
                    switch(_autoLoopPhase){
                        case 2:
                            _divider = 1;
                            break;
                        case 4:
                            _divider = 2;
                            break;
                        case 6:
                            _divider = 8;
                            break;
                        case 14:
                            _state = AUTOLOOPER_STATE_NONE;
                            return;
                    }
                    ++_autoLoopPhase;
                }
                _loopLengthFrame = MAX(1, (UInt32)(_beatDurationSecForCurrentLoopSession * DSPBaselineSampleRate / _divider));
            }
        }
            break;
        default:
            break;
    }
}

-(void)startQuantizedLoop{
    float beatDurationSec = [_beatTracker beatDurationSec];
    if (!isfinite(beatDurationSec) || beatDurationSec <= 0.0f ||
        beatDurationSec * DSPBaselineSampleRate * 2 >= [_ring frames]){
        return;
    }

    if (_divider >= 1.0){
        
        //TODO Fixs
        float pastBeatSec = [_beatTracker pastBeatRelativeSec];
        UInt8 region = 0;
        float posSec = fabs(pastBeatSec);
        UInt32 elapsedFrames = (UInt32)(posSec * DSPBaselineSampleRate);
        UInt32 framesInRegion = MAX(1, (UInt32)(beatDurationSec * DSPBaselineSampleRate / (_divider * 2)));
        region = elapsedFrames / framesInRegion;
        UInt32 offsetFrameInRegion = elapsedFrames % framesInRegion;
        
        if (region % 2 == 0){
            _currentFrameInLoop = offsetFrameInRegion;
        }else{
            _currentFrameInLoop = framesInRegion - offsetFrameInRegion;
        }
        
        _beatDurationSecForCurrentLoopSession = beatDurationSec;
        _loopLengthFrame = MAX(1, (UInt32)(_beatDurationSecForCurrentLoopSession * DSPBaselineSampleRate / _divider));
    }else{
        //divider = 1/2 2bar loop
        
        float currentSecSinceLastBeat = fabs([_beatTracker pastBeatRelativeSec]);
        if (currentSecSinceLastBeat < (beatDurationSec/2.0)){
            _currentFrameInLoop = (SInt32)(currentSecSinceLastBeat * DSPBaselineSampleRate);
        }else{
            _currentFrameInLoop = (SInt32)(-1.0 * (beatDurationSec - currentSecSinceLastBeat) * DSPBaselineSampleRate);
        }
        _beatDurationSecForCurrentLoopSession = beatDurationSec;
        _loopLengthFrame = MAX(1, (UInt32)(_beatDurationSecForCurrentLoopSession * DSPBaselineSampleRate * 2));
        
    }
    [_ring follow];
    _state = AUTOLOOPER_STATE_LOOPING;
}


-(void)exitLoop{
    _state = AUTOLOOPER_STATE_NONE;
    _isAutoLoop = NO;
}

-(void)doubleLoopLength{
    if (_baseDivider == 1){
        return;
    }
    _baseDivider /= 2;
    _divider = _baseDivider;
    
    if (_state == AUTOLOOPER_STATE_LOOPING){
        _loopLengthFrame = MAX(1, (UInt32)(_beatDurationSecForCurrentLoopSession * DSPBaselineSampleRate / _divider));
    }
}

-(void)halveLoopLength{
    if (_baseDivider == 16){
        return;
    }
    _baseDivider *= 2;
    _divider = _baseDivider;
    
    if (_state == AUTOLOOPER_STATE_LOOPING){
        if (_currentFrameInLoop <= _loopLengthFrame/2){
            _loopLengthFrame = MAX(1, (UInt32)(_beatDurationSecForCurrentLoopSession * DSPBaselineSampleRate / _divider));
        }else{
            //update _loopLengthFrame on next rewind.
        }
    }
}

-(UInt32)baseDivider{
    return _baseDivider;
}

-(void)startQuantizedAutoLoop{
    _divider = 1/2.0;
    _isAutoLoop = YES;
    _autoLoopPhase = 1;
    [self startQuantizedLoop];
}

-(void)startQuantizedNormalLoop{
    _divider = _baseDivider;
    [self startQuantizedLoop];
}

-(void)startQuantizedBounceLoopQuad{
    _divider = 1/4.0;
    [self startQuantizedLoop];
}

-(void)startQuantizedBounceLoopDouble{
    _divider = 1/2.0;
    [self startQuantizedLoop];
}

-(void)startQuantizedBounceLoop{
    _divider = 1;
    [self startQuantizedLoop];
}

-(void)startQuantizedBounceLoopHalf{
    _divider = 2;
    [self startQuantizedLoop];
}

-(void)startQuantizedBounceLoopQuarter{
    _divider = 4;
    [self startQuantizedLoop];
}

-(void)startQuantizedBounceLoopEighth{
    _divider = 8;
    [self startQuantizedLoop];
}

-(void)startQuantizedBounceLoopSixteenth{
    _divider = 16;
    [self startQuantizedLoop];
}

-(Boolean)isLooping{
    if (_state == AUTOLOOPER_STATE_NONE){
        return NO;
    }else{
        return YES;
    }
}

@end

