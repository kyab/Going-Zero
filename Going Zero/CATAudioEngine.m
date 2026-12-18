//
//  CATAudioEngine.m
//  Going Zero
//
//  Ported from Scratch Now's AudioEngine.m (0634599d00021e09fcd1e9ff9be0e91a1f761261).
//  Created by kyab on 2017/05/15.
//  Copyright © 2017 kyab. All rights reserved.
//

#import "CATAudioEngine.h"

#ifndef GOING_ZERO_USE_VIRTUAL_DRIVER

#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <math.h>
#import <unistd.h>

static const AudioObjectPropertyAddress DefaultOutputAddress = {
    kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal,
    kAudioObjectPropertyElementMain,
};
static const AudioObjectPropertyAddress OutputRateAddress = {
    kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
    kAudioObjectPropertyElementMain,
};

@interface CATAudioEngine ()
- (BOOL)buildPipeline;
- (void)rebuildPipeline;
- (void)teardownPipeline;
@end

@implementation CATAudioEngine {
    AUGraph _graph;
    AudioUnit _outUnit;
    AudioObjectID _tapID;
    AudioObjectID _aggregateID;
    AudioDeviceIOProcID _ioProcID;
    AudioStreamBasicDescription _tapASBD;
    double _engineSampleRate;
    AudioDeviceID _outputDeviceID;
    AudioObjectPropertyListenerBlock _defaultOutputListener;
    AudioObjectPropertyListenerBlock _outputSampleRateListener;
    NSUInteger _sampleRateObservation;
    BOOL _active;
    BOOL _bIsRecording;
    NSString *_failureMessage;
    __weak id<AudioPipelineDelegate> _delegate;
}

- (void)setRenderDelegate:(id<AudioPipelineDelegate>)delegate{
    _delegate = delegate;
}

static OSStatus RenderOutput(void *context, AudioUnitRenderActionFlags *flags,
                             const AudioTimeStamp *time, UInt32 bus, UInt32 frames,
                             AudioBufferList *buffers){
    CATAudioEngine *engine = (__bridge CATAudioEngine *)context;
    return [engine renderOutput:frames buffers:buffers];
}

- (OSStatus)renderOutput:(UInt32)frames buffers:(AudioBufferList *)buffers{
    if (!buffers || buffers->mNumberBuffers != 2){
        return kAudio_ParamError;
    }
    for (UInt32 i = 0; i < 2; i++){
        const AudioBuffer *buffer = &buffers->mBuffers[i];
        if (!buffer->mData || buffer->mNumberChannels != 1 ||
            buffer->mDataByteSize / sizeof(float) < frames){
            return kAudio_ParamError;
        }
    }
    id<AudioPipelineDelegate> delegate = _delegate;
    if (delegate){
        [delegate audioPipelineRenderLeft:buffers->mBuffers[0].mData
                                   right:buffers->mBuffers[1].mData frames:frames];
    }else{
        bzero(buffers->mBuffers[0].mData, frames * sizeof(float));
        bzero(buffers->mBuffers[1].mData, frames * sizeof(float));
    }
    return noErr;
}

//IOProc attached to the private aggregate device. inInputData carries the tap capture.
static OSStatus TapIOProc(AudioObjectID inDevice,
                          const AudioTimeStamp *inNow,
                          const AudioBufferList *inInputData,
                          const AudioTimeStamp *inInputTime,
                          AudioBufferList *outOutputData,
                          const AudioTimeStamp *inOutputTime,
                          void *inClientData){
    CATAudioEngine *engine = (__bridge CATAudioEngine *)inClientData;
    return [engine handleTapInput:inInputData];
}

static OSStatus ForwardTapInput(const AudioBufferList *input, const AudioStreamBasicDescription *format,
                                id<AudioPipelineDelegate> delegate){
    if (!input || input->mNumberBuffers == 0){
        return noErr;
    }

    // The tap occupies the tail after any input streams from the subdevice.
    UInt32 channels = format->mChannelsPerFrame;
    if (format->mFormatFlags & kAudioFormatFlagIsNonInterleaved){
        if (input->mNumberBuffers < channels){
            return kAudio_ParamError;
        }
        UInt32 first = input->mNumberBuffers - channels;
        const AudioBuffer *left = &input->mBuffers[first];
        const AudioBuffer *right = &input->mBuffers[first + (channels > 1)];
        if (left->mData && right->mData && left->mNumberChannels == 1 && right->mNumberChannels == 1){
            UInt32 frames = MIN(left->mDataByteSize, right->mDataByteSize) / sizeof(float);
            [delegate audioPipelineDidCaptureLeft:left->mData right:right->mData frames:frames];
        }
    }else{
        const AudioBuffer *tap = &input->mBuffers[input->mNumberBuffers - 1];
        if (!tap->mData || tap->mNumberChannels != channels){
            return noErr;
        }
        UInt32 frames = tap->mDataByteSize / sizeof(float) / channels;
        const float *samples = tap->mData;
        if (channels == 1){
            [delegate audioPipelineDidCaptureLeft:samples right:samples frames:frames];
        }else{
            float left[256], right[256];
            for (UInt32 offset = 0; offset < frames; ){
                UInt32 count = MIN(frames - offset, (UInt32)(sizeof(left) / sizeof(left[0])));
                for (UInt32 i = 0; i < count; i++){
                    left[i] = samples[(offset + i) * channels];
                    right[i] = samples[(offset + i) * channels + 1];
                }
                [delegate audioPipelineDidCaptureLeft:left right:right frames:count];
                offset += count;
            }
        }
    }
    return noErr;
}

- (OSStatus)handleTapInput:(const AudioBufferList *)input{
    return ForwardTapInput(input, &_tapASBD, _delegate);
}

- (AudioDeviceID)defaultOutputDevice{
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    OSStatus status = AudioObjectGetPropertyData(kAudioObjectSystemObject, &DefaultOutputAddress,
                                                 0, NULL, &size, &device);
    return status == noErr ? device : kAudioObjectUnknown;
}

- (BOOL)registerOutputListeners{
    __weak CATAudioEngine *weakSelf = self;
    _defaultOutputListener = ^(UInt32 count, const AudioObjectPropertyAddress addresses[]){
        CATAudioEngine *engine = weakSelf;
        if (engine && engine->_active && [engine defaultOutputDevice] != engine->_outputDeviceID){
            [engine rebuildPipeline];
        }
    };
    OSStatus status = AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &DefaultOutputAddress,
                                                          dispatch_get_main_queue(), _defaultOutputListener);
    if (status != noErr){
        _defaultOutputListener = nil;
        NSLog(@"Failed to watch the default output: %d", status);
        return NO;
    }
    return YES;
}

- (BOOL)registerSampleRateListener{
    AudioDeviceID observedDevice = _outputDeviceID;
    NSUInteger observation = _sampleRateObservation;
    __weak CATAudioEngine *weakSelf = self;
    _outputSampleRateListener = ^(UInt32 count, const AudioObjectPropertyAddress addresses[]){
        CATAudioEngine *engine = weakSelf;
        if (engine && engine->_active && engine->_sampleRateObservation == observation){
            [engine rebuildPipeline];
        }
    };
    OSStatus status = AudioObjectAddPropertyListenerBlock(observedDevice, &OutputRateAddress,
                                                          dispatch_get_main_queue(), _outputSampleRateListener);
    if (status != noErr){
        _outputSampleRateListener = nil;
        NSLog(@"Failed to watch the output sample rate: %d", status);
        return NO;
    }
    return YES;
}

- (void)start{
    if (_active){
        return;
    }
    if (![self registerOutputListeners]){
        [_delegate audioPipelineDidFail:@"Going Zero could not monitor the default output. Select an output device in System Settings, then retry."];
        return;
    }
    _active = YES;
    [self rebuildPipeline];
}

- (void)rebuildPipeline{
    [self teardownPipeline];
    _failureMessage = @"Going Zero could not set up the selected output for low-latency audio. Select a different output device in System Settings, then retry.";
    if ([self buildPipeline]){
        [_delegate audioPipelineDidConfigureSampleRate:_engineSampleRate];
        if (AUGraphStart(_graph) == noErr && [self startInput]){
            return;
        }
    }
    NSString *message = _failureMessage;
    [self shutdown];
    [_delegate audioPipelineDidFail:message];
}

- (void)teardownPipeline{
    ++_sampleRateObservation;
    if (_outputSampleRateListener){
        AudioObjectRemovePropertyListenerBlock(_outputDeviceID, &OutputRateAddress,
                                               dispatch_get_main_queue(), _outputSampleRateListener);
        _outputSampleRateListener = nil;
    }
    [self stopInput];
    if (_graph){
        AUGraphStop(_graph);
    }
    [self teardownCapturePath];
    [self teardownOutput];
}

- (void)shutdown{
    _active = NO;
    if (_defaultOutputListener){
        AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &DefaultOutputAddress,
                                               dispatch_get_main_queue(), _defaultOutputListener);
        _defaultOutputListener = nil;
    }
    [self teardownPipeline];
}

// Create every resource that is tied to the current default output device.
-(BOOL)buildPipeline{
    _outputDeviceID = [self defaultOutputDevice];
    if (_outputDeviceID == kAudioObjectUnknown || ![self registerSampleRateListener]){
        return NO;
    }

    // Create a tap bound to the current output device.
    if (![self createProcessTap]){
        return NO;
    }

    if (![self readTapFormat]){
        return NO;
    }

    if (![self initializeOutput]){
        return NO;
    }

    if (![self setupLowLatencyOutput]){
        return NO;
    }

    if (![self createAggregateDevice]){
        return NO;
    }

    if (![self setupAggregateBufferFrameSize]){
        return NO;
    }

    if (![self createIOProc]){
        return NO;
    }

    return YES;
}

-(BOOL)createProcessTap{

    //Translate own PID to an AudioObjectID so we can exclude ourselves
    //(prevents the processed output from looping back into the tap)
    pid_t pid = getpid();
    AudioObjectID ownProcessObj = kAudioObjectUnknown;
    AudioObjectPropertyAddress propAddress;
    propAddress.mSelector = kAudioHardwarePropertyTranslatePIDToProcessObject;
    propAddress.mScope = kAudioObjectPropertyScopeGlobal;
    propAddress.mElement = kAudioObjectPropertyElementMain;
    UInt32 size = sizeof(ownProcessObj);
    OSStatus ret = AudioObjectGetPropertyData(kAudioObjectSystemObject, &propAddress,
                                              sizeof(pid), &pid, &size, &ownProcessObj);
    if (ret != noErr || ownProcessObj == kAudioObjectUnknown){
        NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
        NSLog(@"Failed to translate PID to process object = %d(%@)", ret, [err description]);
        return NO;
    }

    CFStringRef outputUID = NULL;
    size = sizeof(outputUID);
    propAddress.mSelector = kAudioDevicePropertyDeviceUID;
    propAddress.mScope = kAudioObjectPropertyScopeGlobal;
    propAddress.mElement = kAudioObjectPropertyElementMain;
    ret = AudioObjectGetPropertyData(_outputDeviceID, &propAddress, 0, NULL, &size, &outputUID);
    if (ret != noErr || outputUID == NULL){
        NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
        NSLog(@"Failed to get output device UID for tap = %d(%@)", ret, [err description]);
        return NO;
    }

    NSMutableArray<NSNumber *> *exclude = [NSMutableArray arrayWithObject:@(ownProcessObj)];


    CATapDescription *desc = [[CATapDescription alloc]
                              initExcludingProcesses:exclude
                              andDeviceUID:(__bridge NSString *)outputUID
                              withStream:0];
    CFRelease(outputUID);
    desc.muteBehavior = CATapMutedWhenTapped;
    desc.privateTap = YES;
    desc.name = @"Going Zero Tap";

    ret = AudioHardwareCreateProcessTap(desc, &_tapID);
    if (ret != noErr || _tapID == kAudioObjectUnknown){
        NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
        NSLog(@"Failed AudioHardwareCreateProcessTap = %d(%@)", ret, [err description]);
        return NO;
    }

    NSLog(@"Process tap created. tapID=%u excludeCount=%lu", _tapID, (unsigned long)exclude.count);
    return YES;
}

-(BOOL)readTapFormat{

    AudioObjectPropertyAddress propAddress;
    propAddress.mSelector = kAudioTapPropertyFormat;
    propAddress.mScope = kAudioObjectPropertyScopeGlobal;
    propAddress.mElement = kAudioObjectPropertyElementMain;

    UInt32 size = sizeof(_tapASBD);
    OSStatus ret = AudioObjectGetPropertyData(_tapID, &propAddress, 0, NULL, &size, &_tapASBD);
    if (ret != noErr){
        NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
        NSLog(@"Failed to get tap format = %d(%@)", ret, [err description]);
        return NO;
    }

    AudioFormatFlags required = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    UInt32 channelsPerBuffer = (_tapASBD.mFormatFlags & kAudioFormatFlagIsNonInterleaved)
        ? 1 : _tapASBD.mChannelsPerFrame;
    if (_tapASBD.mFormatID != kAudioFormatLinearPCM ||
        (_tapASBD.mFormatFlags & required) != required ||
        _tapASBD.mBytesPerFrame != channelsPerBuffer * sizeof(float) ||
        _tapASBD.mBitsPerChannel != 32 || _tapASBD.mChannelsPerFrame == 0 ||
        !isfinite(_tapASBD.mSampleRate) || _tapASBD.mSampleRate <= 0){
        NSLog(@"Unsupported device tap PCM format");
        return NO;
    }
    _engineSampleRate = _tapASBD.mSampleRate;

    NSLog(@"Tap format: rate=%f ch=%u flags=0x%x bytesPerFrame=%u",
          _tapASBD.mSampleRate, _tapASBD.mChannelsPerFrame,
          _tapASBD.mFormatFlags, _tapASBD.mBytesPerFrame);

    return YES;
}

-(BOOL)createAggregateDevice{

    //The aggregate must be anchored to a real output device as its main
    //sub-device; a tap-only aggregate silently produces zero samples.
    CFStringRef outputUID = NULL;
    UInt32 size = sizeof(outputUID);
    AudioObjectPropertyAddress propAddress;
    propAddress.mSelector = kAudioDevicePropertyDeviceUID;
    propAddress.mScope = kAudioObjectPropertyScopeGlobal;
    propAddress.mElement = kAudioObjectPropertyElementMain;
    OSStatus ret = AudioObjectGetPropertyData(_outputDeviceID, &propAddress, 0, NULL, &size, &outputUID);
    if (ret != noErr || outputUID == NULL){
        NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
        NSLog(@"Failed to get output device UID = %d(%@)", ret, [err description]);
        return NO;
    }

    //Tap UID (safer to read it back from the tap object than to rely on the description)
    CFStringRef tapUID = NULL;
    size = sizeof(tapUID);
    propAddress.mSelector = kAudioTapPropertyUID;
    ret = AudioObjectGetPropertyData(_tapID, &propAddress, 0, NULL, &size, &tapUID);
    if (ret != noErr || tapUID == NULL){
        NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
        NSLog(@"Failed to get tap UID = %d(%@)", ret, [err description]);
        CFRelease(outputUID);
        return NO;
    }

    NSString *aggregateUID = [NSString stringWithFormat:@"com.kyab.Going-Zero.tap-aggregate.%@",
                              [NSUUID UUID].UUIDString];
    NSDictionary *aggDesc = @{
        @kAudioAggregateDeviceNameKey          : @"Going Zero Tap Aggregate",
        @kAudioAggregateDeviceUIDKey           : aggregateUID,
        @kAudioAggregateDeviceMainSubDeviceKey : (__bridge NSString *)outputUID,
        @kAudioAggregateDeviceIsPrivateKey     : @YES,
        @kAudioAggregateDeviceIsStackedKey     : @NO,
        @kAudioAggregateDeviceTapAutoStartKey  : @YES,
        @kAudioAggregateDeviceSubDeviceListKey : @[
            @{ @kAudioSubDeviceUIDKey : (__bridge NSString *)outputUID },
        ],
        @kAudioAggregateDeviceTapListKey       : @[
            @{ @kAudioSubTapUIDKey : (__bridge NSString *)tapUID,
               @kAudioSubTapDriftCompensationKey : @NO },
        ],
    };

    ret = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)aggDesc, &_aggregateID);
    CFRelease(outputUID);
    CFRelease(tapUID);

    if (ret != noErr || _aggregateID == kAudioObjectUnknown){
        NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
        NSLog(@"Failed AudioHardwareCreateAggregateDevice = %d(%@)", ret, [err description]);
        return NO;
    }

    NSLog(@"Aggregate device created. aggregateID=%u", _aggregateID);
    return YES;
}

// Request a smaller IO period on the tap aggregate.
-(BOOL)setupAggregateBufferFrameSize{
    const UInt32 desiredFrameSize = 64;

    AudioObjectPropertyAddress propAddress;
    propAddress.mSelector = kAudioDevicePropertyBufferFrameSizeRange;
    propAddress.mScope = kAudioObjectPropertyScopeGlobal;
    propAddress.mElement = kAudioObjectPropertyElementMain;

    AudioValueRange range = {0};
    UInt32 size = sizeof(range);
    OSStatus ret = AudioObjectGetPropertyData(_aggregateID, &propAddress, 0, NULL, &size, &range);
    if (ret != noErr){
        NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
        NSLog(@"Failed to get aggregate BufferFrameSizeRange = %d(%@)", ret, [err description]);
        return NO;
    }

    NSLog(@"Aggregate BufferFrameSizeRange: min=%.0f max=%.0f (desired=%u)",
          range.mMinimum, range.mMaximum, desiredFrameSize);

    if ((Float64)desiredFrameSize < range.mMinimum ||
        (Float64)desiredFrameSize > range.mMaximum){
        NSLog(@"Desired BufferFrameSize %u is outside aggregate range [%.0f, %.0f]",
              desiredFrameSize, range.mMinimum, range.mMaximum);
        return NO;
    }

    propAddress.mSelector = kAudioDevicePropertyBufferFrameSize;
    UInt32 frameSize = desiredFrameSize;
    ret = AudioObjectSetPropertyData(_aggregateID, &propAddress, 0, NULL,
                                     sizeof(frameSize), &frameSize);
    if (ret != noErr){
        NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
        NSLog(@"Failed to set aggregate BufferFrameSize=%u = %d(%@)",
              desiredFrameSize, ret, [err description]);
        return NO;
    }

    UInt32 actualFrameSize = 0;
    size = sizeof(actualFrameSize);
    ret = AudioObjectGetPropertyData(_aggregateID, &propAddress, 0, NULL, &size, &actualFrameSize);
    if (ret != noErr){
        NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
        NSLog(@"Failed to read back aggregate BufferFrameSize = %d(%@)", ret, [err description]);
        return NO;
    }

    if (actualFrameSize != desiredFrameSize){
        if (actualFrameSize == 0){
            NSLog(@"Aggregate BufferFrameSize mismatch: desired=%u actual=%u",
                  desiredFrameSize, actualFrameSize);
            return NO;
        }
        NSLog(@"Aggregate BufferFrameSize mismatch: desired=%u actual=%u; using actual",
              desiredFrameSize, actualFrameSize);
        return YES;
    }

    NSLog(@"Aggregate BufferFrameSize set to %u", actualFrameSize);
    return YES;
}

-(BOOL)createIOProc{

    OSStatus ret = AudioDeviceCreateIOProcID(_aggregateID, TapIOProc,
                                             (__bridge void *)self, &_ioProcID);
    if (ret != noErr || _ioProcID == NULL){
        NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
        NSLog(@"Failed AudioDeviceCreateIOProcID = %d(%@)", ret, [err description]);
        return NO;
    }

    return YES;
}


- (BOOL)initializeOutput{
    OSStatus ret = noErr;

    ret = NewAUGraph(&_graph);
    if (ret != noErr) {
        NSLog(@"failed to create AU Graph");
        return NO;
    }
    ret = AUGraphOpen(_graph);
    if (ret != noErr) {
        NSLog(@"failed to open AU Graph");
        return NO;
    }

    AudioComponentDescription cd;

    cd.componentType = kAudioUnitType_Output;
    cd.componentSubType = kAudioUnitSubType_HALOutput;
    cd.componentManufacturer = kAudioUnitManufacturer_Apple;
    cd.componentFlags = 0;
    cd.componentFlagsMask = 0;
    AUNode outNode;
    ret = AUGraphAddNode(_graph, &cd, &outNode);
    if (ret != noErr){
        NSLog(@"failed to AUGraphAddNode");
        return NO;
    }
    ret = AUGraphNodeInfo(_graph, outNode, NULL, &_outUnit);
    if (ret != noErr){
        NSLog(@"failed to AUGraphNodeInfo");
        return NO;
    }


    //set callback to supply our audio data
    AURenderCallbackStruct callbackInfo;
    callbackInfo.inputProc = RenderOutput;
    callbackInfo.inputProcRefCon = (__bridge void * _Nullable)(self);
    ret = AUGraphSetNodeInputCallback(_graph, outNode, 0, &callbackInfo);
    if (ret != noErr){
        NSLog(@"failed to set callback for Output");
        return NO;
    }

    // Bind the device before setting the client format, so the HAL never
    // initializes the graph against a different output rate.
    ret = AudioUnitSetProperty(_outUnit, kAudioOutputUnitProperty_CurrentDevice,
                               kAudioUnitScope_Global, 0, &_outputDeviceID, sizeof(_outputDeviceID));
    if (ret != noErr){
        NSLog(@"Failed to bind the output device: %d", ret);
        return NO;
    }
    AudioStreamBasicDescription deviceFormat = {0};
    UInt32 deviceFormatSize = sizeof(deviceFormat);
    ret = AudioUnitGetProperty(_outUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output,
                               0, &deviceFormat, &deviceFormatSize);
    if (ret != noErr || deviceFormat.mSampleRate != _engineSampleRate){
        NSLog(@"Tap rate %.0f does not match the output stream rate %.0f (status %d)",
              _engineSampleRate, deviceFormat.mSampleRate, ret);
        _failureMessage = @"The system audio capture rate does not match the output stream. Select the output in System Settings or check its format in Audio MIDI Setup, then retry.";
        return NO;
    }

    AudioStreamBasicDescription asbd = {0};
    UInt32 size = sizeof(asbd);
    asbd.mSampleRate = _engineSampleRate;   // Follow the device-specific tap format.
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
    asbd.mBytesPerPacket = 4;
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = 4;
    asbd.mChannelsPerFrame = 2;
    asbd.mBitsPerChannel = 32;


    ret = AudioUnitSetProperty(_outUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, size);
    if (ret != noErr){
        NSLog(@"failed to kAudioUnitProperty_StreamFormat for output(I)");
        return NO;
    }

    ret = AUGraphInitialize(_graph);
    if (ret != noErr){
        NSLog(@"failed to AUGraphInitialize");
        return NO;
    }

    return YES;

}


-(BOOL)setupLowLatencyOutput{
    AudioObjectPropertyAddress propAddress;
    propAddress.mSelector = kAudioDevicePropertyBufferFrameSize;
    propAddress.mScope = kAudioObjectPropertyScopeGlobal;
    propAddress.mElement = kAudioObjectPropertyElementMain;
    UInt32 frameSize = 32;
    OSStatus ret = AudioObjectSetPropertyData(_outputDeviceID,
                                     &propAddress,0, NULL, sizeof(UInt32), &frameSize);
    if(ret != noErr){
        NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
        NSLog(@"Failed to set Device for Output = %d(%@)", ret, [err description]);
        return NO;
    }

    return YES;
}

-(BOOL)startInput{
    //Note: this is the call that triggers the TCC dialog (System Audio Recording)
    if (_aggregateID == kAudioObjectUnknown || _ioProcID == NULL){
        NSLog(@"Cannot start input without a tap aggregate device");
        return NO;
    }
    OSStatus ret = AudioDeviceStart(_aggregateID, _ioProcID);
    if (ret != noErr){
        NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
        NSLog(@"Failed to start tap aggregate device. err=%d(%@)", ret, [err description]);
        _failureMessage = @"Going Zero could not start system audio capture. Allow Going Zero to record system audio in System Settings → Privacy & Security, then quit and reopen Going Zero if macOS asks you to. Otherwise, select another output device and retry.";
        return NO;
    }
    _bIsRecording = YES;
    NSLog(@"Tap aggregate device started");
    return YES;
}

-(BOOL)stopInput{
    if (_bIsRecording){
        _bIsRecording = NO;
        OSStatus ret = AudioDeviceStop(_aggregateID, _ioProcID);
        if (ret != noErr){
            NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
            NSLog(@"Failed to stop tap aggregate device = %d(%@)", ret, [err description]);
            return NO;
        }
    }

    return YES;
}

-(void)teardownCapturePath{
    if (_aggregateID != kAudioObjectUnknown && _ioProcID != NULL){
        OSStatus ret = AudioDeviceDestroyIOProcID(_aggregateID, _ioProcID);
        if (ret != noErr){
            NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
            NSLog(@"Failed to destroy tap IOProc = %d(%@)", ret, [err description]);
        }
        _ioProcID = NULL;
    }
    if (_aggregateID != kAudioObjectUnknown){
        OSStatus ret = AudioHardwareDestroyAggregateDevice(_aggregateID);
        if (ret != noErr){
            NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
            NSLog(@"Failed to destroy tap aggregate device = %d(%@)", ret, [err description]);
        }
        _aggregateID = kAudioObjectUnknown;
    }
    if (_tapID != kAudioObjectUnknown){
        OSStatus ret = AudioHardwareDestroyProcessTap(_tapID);
        if (ret != noErr){
            NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
            NSLog(@"Failed to destroy process tap = %d(%@)", ret, [err description]);
        }
        _tapID = kAudioObjectUnknown;
    }
}

-(void)teardownOutput{
    if (_graph == NULL){
        _outUnit = NULL;
        return;
    }

    OSStatus ret = AUGraphUninitialize(_graph);
    if (ret != noErr){
        NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
        NSLog(@"Failed to uninitialize output graph = %d(%@)", ret, [err description]);
    }
    ret = DisposeAUGraph(_graph);
    if (ret != noErr){
        NSError *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:ret userInfo:nil];
        NSLog(@"Failed to dispose output graph = %d(%@)", ret, [err description]);
    }
    _graph = NULL;
    _outUnit = NULL;
}

@end

#endif
