//
//  RingBuffer.h
//
//  Created by kyab on 2017/05/16.
//  Copyright © 2017年 kyab. All rights reserved.
//

#import <Foundation/Foundation.h>

#import "filter/DSPBaseline.h"

#define RING_SIZE_SAMPLE (DSPBaselineSampleRate * 30)

@interface RingBuffer : NSObject
{
    float *_leftBuf;
    float *_rightBuf;
    
    UInt32 _bufSize;    //actual size
    
    // The capture callback publishes the write cursor to the render callback.
    _Atomic(UInt32) _recordFrame;
    UInt32 _playFrame;
    UInt32 _dryFrame;
    UInt32 _custom0Frame;
    
    UInt32 _minOffsetFrame;
}


-(float *)writePtrLeft;
-(float *)writePtrRight;
// Deliberately leaves the ring, raw samples, and all cursors intact.
-(void)setSamplingRate:(double)samplingRate;
-(void)advanceWritePtrSample:(SInt32)sample;
-(float *)readPtrLeft;
-(float *)readPtrRight;
-(UInt32)advanceReadPtrSample:(SInt32)sample;
-(float *)dryPtrLeft;
-(float *)dryPtrRight;
-(UInt32)advanceDryPtrSample:(SInt32)sample;
-(float *)customPtr0Left;
-(float *)customPtr0Right;
-(UInt32)advanceCustomPtr0Sample:(SInt32)sample;
-(void)setCustomPtr0Sample:(UInt32)sample;

-(float *)startPtrLeft;
-(float *)startPtrRight;


-(void)follow;
-(void)followWithOffset:(UInt32)offset;

-(Boolean)isShortage;

-(UInt32)frames;
//-(UInt32)bufSize;

-(UInt32)recordFrame;
-(UInt32)playFrame;

-(UInt32)readWriteOffset;

-(void)setMinOffset:(UInt32) offset;
-(void)setPlayFrame:(UInt32) frame;

-(void)reset;

-(SInt32)offsetToRecordFrameFrom:(SInt32)frame;
-(SInt32)offsetToPlayFrameFrom:(SInt32)frame;


@end
