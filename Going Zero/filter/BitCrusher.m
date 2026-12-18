//
//  BitCrusher.m
//  Going Zero
//
//  Created by kyab on 2021/06/05.
//  Copyright © 2021 kyab. All rights reserved.
//

#import "BitCrusher.h"
#import "DSPBaseline.h"

@implementation BitCrusher

-(void)setSamplingRate:(double)samplingRate{}

-(id)init{
    self = [super init];
    _bypass = YES;
    
    return self;
}

-(void)setActive:(Boolean)active{
    if (active){
        if (_bypass) _holdPhase = 0;
        _bypass = NO;
    }else{
        _bypass = YES;
    }
}

-(void)processLeft:(float *)leftBuf right:(float *)rightBuf samples:(UInt32)numSamples{
    if (_bypass) return;

    const float factor = 16.0f;
    // Alternate integer hold lengths so the average hold stays 8/44100 s.
    for (UInt32 i = 0; i < numSamples; i++){
        if (_holdPhase <= 0){
            _heldLeft = roundf(leftBuf[i] * factor) / factor;
            _heldRight = roundf(rightBuf[i] * factor) / factor;
            _holdPhase += 8 * DSPBaselineSampleRate;
        }
        leftBuf[i] = _heldLeft;
        rightBuf[i] = _heldRight;
        _holdPhase -= DSPLegacySampleRate;
    }
}

@end
