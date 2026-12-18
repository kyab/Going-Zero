//
//  TrillReverce.m
//  Going Zero
//
//  Created by kyab on 2021/05/29.
//  Copyright © 2021 kyab. All rights reserved.
//

#import "TrillReverse.h"

@implementation TrillReverse

-(void)setSamplingRate:(double)samplingRate{}

- (id)init{
    self = [super init];
    _ring = [[RingBuffer alloc] init];
    [_ring setMinOffset:0];
    
    _bypass = YES;
    _forward = YES;
    _count = 0;
    _durationSec = 0.1;
    
    _miniFadeIn = [[MiniFaderIn alloc] init];
    _miniFadeOut = [[MiniFaderOut alloc] init];
    return self;
    
}

-(void)setActive:(Boolean)active{
    if(active){
        _bypass = NO;
    }else{
        [_miniFadeIn startFadeIn];
        _bypass = YES;
    }
}

-(void)setDurationSecond:(float)durationSecond{
    _durationSec = durationSecond;
}

-(void)processLeft:(float *)leftBuf right:(float *)rightBuf samples:(UInt32)numSamples{
    if (_bypass){
        [_miniFadeIn processLeft:leftBuf right:rightBuf samples:numSamples];
        return;
    }
    
    //store
    float *dstL = [_ring writePtrLeft];
    float *dstR = [_ring writePtrRight];
    
    
    // Round once so the integer fade trigger also works for fractional frame lengths.
    const SInt32 durationFrames = (SInt32)fmax(1.0, round(_durationSec * DSPBaselineSampleRate));
    const SInt32 fadeOutStart = MAX(0, durationFrames - FADE_SAMPLE_NUM);

    //process
    for (int i = 0; i < numSamples; i++){
        
        dstL[i] = leftBuf[i];
        dstR[i] = rightBuf[i];
        [_ring advanceWritePtrSample:1];
        
        
        if (![_ring readPtrLeft] || ![_ring readPtrRight]){
            NSLog(@"Bug!");
        }
        leftBuf[i] = [_ring readPtrLeft][0];
        rightBuf[i] = [_ring readPtrRight][0];
        if (_count == fadeOutStart){
            [_miniFadeOut startFadeOut];
        }
        if (_forward){
            [_ring advanceReadPtrSample:1];
            if (_count >= fadeOutStart){
                [_miniFadeOut processLeft:&leftBuf[i] right:&rightBuf[i] samples:1];
            }
            
            if (_count < FADE_SAMPLE_NUM){
                [_miniFadeIn processLeft:&leftBuf[i] right:&rightBuf[i] samples:1];
            }
            
        }else{
            [_ring advanceReadPtrSample:-1];
            if (_count < FADE_SAMPLE_NUM){
                [_miniFadeIn processLeft:&leftBuf[i] right:&rightBuf[i] samples:1];
            }
            if (_count >= fadeOutStart){
                [_miniFadeOut processLeft:&leftBuf[i] right:&rightBuf[i] samples:1];
            }
        }
        
        _count++;
        if (_count >= durationFrames){
            if(_forward){
                NSLog(@"now reverse");
                _forward = NO;
                [_miniFadeIn startFadeIn];
            }else{
                NSLog(@"now forward");
                _forward = YES;
                [_ring follow];
                [_miniFadeIn startFadeIn];
            }
            _count = 0;
        }
    }
}

@end
