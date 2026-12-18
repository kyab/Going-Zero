//
//  BitCrusher.h
//  Going Zero
//
//  Created by kyab on 2021/06/05.
//  Copyright © 2021 kyab. All rights reserved.
//

#import <Foundation/Foundation.h>


NS_ASSUME_NONNULL_BEGIN

@interface BitCrusher : NSObject{
    SInt32 _holdPhase;
    float _heldLeft;
    float _heldRight;
    Boolean _bypass;
}

-(void)setActive:(Boolean)active;
-(void)setSamplingRate:(double)samplingRate;
-(void)processLeft:(float *)leftBuf right:(float *)rightBuf samples:(UInt32)numSamples;


@end

NS_ASSUME_NONNULL_END
