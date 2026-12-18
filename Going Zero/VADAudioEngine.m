#import "VADAudioEngine.h"

#ifdef GOING_ZERO_USE_VIRTUAL_DRIVER

#import <AudioToolbox/AudioToolbox.h>
#import <stdatomic.h>
#import <stddef.h>
#import <stdlib.h>
#import <string.h>

static NSString *const VirtualDeviceName = @"Going Zero Device";
static NSString *const SelectOutput =
    @"Select a stereo output other than Going Zero Device in System Settings → Sound, then Retry.";
static NSString *const MatchRates =
    @"In Audio MIDI Setup, set Going Zero Device and your output to the same format: 44.1 kHz or 48 kHz. Then Retry.";

static const AudioObjectPropertyAddress DeviceList = {
    kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
};
static const AudioObjectPropertyAddress DefaultOutput = {
    kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
};
static const AudioObjectPropertyAddress NominalRate = {
    kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
};
static const AudioObjectPropertyAddress MasterVolume = {
    kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain
};

static void RequestLowLatencyPeriod(AudioDeviceID device)
{
    const AudioObjectPropertyAddress address = {
        kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    const UInt32 frames = 32;
    OSStatus status = AudioObjectSetPropertyData(device, &address, 0, NULL, sizeof(frames), &frames);
    if (status != noErr) {
        NSLog(@"Going Zero Device path: device %u did not accept a %u-frame period (%d)", device, frames, status);
    }
}

static OSStatus ReadProperty(AudioObjectID object, const AudioObjectPropertyAddress *address,
                             UInt32 size, void *value)
{
    return AudioObjectGetPropertyData(object, address, 0, NULL, &size, value);
}

static AudioDeviceID FindVirtualDevice(void)
{
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &DeviceList, 0, NULL, &size) != noErr ||
        size == 0) {
        return kAudioObjectUnknown;
    }

    AudioDeviceID *devices = malloc(size);
    if (devices == NULL) {
        return kAudioObjectUnknown;
    }

    AudioDeviceID found = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &DeviceList, 0, NULL, &size, devices) == noErr) {
        const AudioObjectPropertyAddress nameAddress = {
            kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
        };
        for (UInt32 i = 0; i < size / sizeof(*devices); ++i) {
            CFStringRef name = NULL;
            if (ReadProperty(devices[i], &nameAddress, sizeof(name), &name) == noErr && name != NULL) {
                BOOL matches = [(__bridge NSString *)name caseInsensitiveCompare:VirtualDeviceName] == NSOrderedSame;
                CFRelease(name);
                if (matches) {
                    found = devices[i];
                    break;
                }
            }
        }
    }
    free(devices);
    return found;
}

static BOOL IsAvailableOutput(AudioDeviceID device)
{
    if (device == kAudioObjectUnknown) {
        return NO;
    }

    const AudioObjectPropertyAddress aliveAddress = {
        kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    const AudioObjectPropertyAddress streamsAddress = {
        kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain
    };
    UInt32 alive = 0;
    UInt32 streamSize = 0;
    return ReadProperty(device, &aliveAddress, sizeof(alive), &alive) == noErr && alive &&
        AudioObjectGetPropertyDataSize(device, &streamsAddress, 0, NULL, &streamSize) == noErr &&
        streamSize >= sizeof(AudioStreamID);
}

static void CopyMasterVolume(AudioDeviceID from, AudioDeviceID to)
{
    Float32 scalar = 0;
    if (ReadProperty(from, &MasterVolume, sizeof(scalar), &scalar) == noErr) {
        AudioObjectSetPropertyData(to, &MasterVolume, 0, NULL, sizeof(scalar), &scalar);
    }
}

static OSStatus SetUnitIO(AudioUnit unit, AudioUnitScope scope, AudioUnitElement bus, UInt32 enabled)
{
    return AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, scope, bus,
                                &enabled, sizeof(enabled));
}

static OSStatus CreateHALUnit(AudioUnit *unit, AudioDeviceID device, BOOL capture)
{
    const AudioComponentDescription description = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_HALOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple
    };
    AudioComponent component = AudioComponentFindNext(NULL, &description);
    if (!component) {
        return kAudioUnitErr_FailedInitialization;
    }

    OSStatus status = AudioComponentInstanceNew(component, unit);
    if (status != noErr) {
        return status;
    }
    // Enable the desired side before disabling the other side and binding the device.
    status = capture ? SetUnitIO(*unit, kAudioUnitScope_Input, 1, 1)
                     : SetUnitIO(*unit, kAudioUnitScope_Output, 0, 1);
    if (status == noErr) {
        status = capture ? SetUnitIO(*unit, kAudioUnitScope_Output, 0, 0)
                         : SetUnitIO(*unit, kAudioUnitScope_Input, 1, 0);
    }
    if (status == noErr) {
        status = AudioUnitSetProperty(*unit, kAudioOutputUnitProperty_CurrentDevice,
                                      kAudioUnitScope_Global, 0, &device, sizeof(device));
    }
    return status;
}

static BOOL HasNativeStereoRate(AudioUnit unit, BOOL capture, Float64 rate)
{
    AudioStreamBasicDescription native = {0};
    UInt32 size = sizeof(native);
    // The device-facing side is the opposite of the client-facing side on each bus.
    const AudioUnitScope scope = capture ? kAudioUnitScope_Input : kAudioUnitScope_Output;
    return AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, scope, capture ? 1 : 0,
                                &native, &size) == noErr &&
        native.mFormatID == kAudioFormatLinearPCM && native.mChannelsPerFrame >= 2 &&
        native.mSampleRate == rate;
}

static OSStatus SetClientFormat(AudioUnit unit, BOOL capture, Float64 rate)
{
    const AudioStreamBasicDescription format = {
        .mSampleRate = rate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
        .mBytesPerPacket = sizeof(float),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = sizeof(float),
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 32
    };
    return AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                                capture ? kAudioUnitScope_Output : kAudioUnitScope_Input,
                                capture ? 1 : 0, &format, sizeof(format));
}

static BOOL HasPlanarStereoBuffers(const AudioBufferList *buffers, UInt32 frames)
{
    if (!buffers || buffers->mNumberBuffers != 2 || frames > UINT32_MAX / sizeof(float)) {
        return NO;
    }
    const UInt32 bytes = frames * sizeof(float);
    for (UInt32 i = 0; i < 2; ++i) {
        const AudioBuffer *buffer = &buffers->mBuffers[i];
        if (buffer->mNumberChannels != 1 || !buffer->mData || buffer->mDataByteSize < bytes) {
            return NO;
        }
    }
    return YES;
}

static void DisposeHALUnit(AudioUnit *unit)
{
    if (*unit) {
        AudioUnitUninitialize(*unit);
        AudioComponentInstanceDispose(*unit);
        *unit = NULL;
    }
}

@implementation VADAudioEngine {
    __weak id<AudioPipelineDelegate> _delegate;
    AudioUnit _captureUnit;
    AudioUnit _renderUnit;
    AudioDeviceID _virtualDevice;
    AudioDeviceID _outputDevice;
    AudioDeviceID _initialOutput;
    Float64 _sampleRate;
    BOOL _active;
    BOOL _ownsRoute;
    atomic_bool _forwardAudio;

    AudioObjectPropertyListenerBlock _devicesListener;
    AudioObjectPropertyListenerBlock _captureRateListener;
    AudioObjectPropertyListenerBlock _outputRateListener;
    AudioObjectPropertyListenerBlock _volumeListener;
    NSUInteger _observationGeneration;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        atomic_init(&_forwardAudio, false);
    }
    return self;
}

- (void)setRenderDelegate:(id<AudioPipelineDelegate>)delegate
{
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setRenderDelegate:delegate]; });
        return;
    }
    _delegate = delegate;
}

static OSStatus Capture(void *context, AudioUnitRenderActionFlags *flags,
                        const AudioTimeStamp *time, UInt32 bus, UInt32 frames, AudioBufferList *unused __unused)
{
    return [(__bridge VADAudioEngine *)context captureWithFlags:flags time:time bus:bus frames:frames];
}

static OSStatus Render(void *context, AudioUnitRenderActionFlags *flags,
                       const AudioTimeStamp *time __unused, UInt32 bus __unused, UInt32 frames, AudioBufferList *buffers)
{
    return [(__bridge VADAudioEngine *)context renderWithFlags:flags frames:frames buffers:buffers];
}

- (OSStatus)captureWithFlags:(AudioUnitRenderActionFlags *)flags time:(const AudioTimeStamp *)time
                        bus:(UInt32)bus frames:(UInt32)frames
{
    if (frames == 0 || !atomic_load_explicit(&_forwardAudio, memory_order_acquire)) {
        return noErr;
    }

    // Null data pointers ask the unit for buffers sized for this hardware slice.
    // This stack object holds only the two channel descriptors, never the samples.
    struct {
        AudioBufferList list;
        AudioBuffer right;
    } storage = { .list = { .mNumberBuffers = 2, .mBuffers = {{ .mNumberChannels = 1 }} },
                  .right = { .mNumberChannels = 1 } };
    _Static_assert(offsetof(__typeof__(storage), right) == offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer),
                   "The right channel must directly follow the first buffer descriptor");

    AudioBufferList *buffers = &storage.list;
    OSStatus status = AudioUnitRender(_captureUnit, flags, time, bus, frames, buffers);
    if (status != noErr) {
        return status;
    }
    if (!HasPlanarStereoBuffers(buffers, frames)) {
        return kAudioUnitErr_FormatNotSupported;
    }
    if (atomic_load_explicit(&_forwardAudio, memory_order_acquire)) {
        [_delegate audioPipelineDidCaptureLeft:storage.list.mBuffers[0].mData right:storage.right.mData frames:frames];
    }
    return noErr;
}

- (OSStatus)renderWithFlags:(AudioUnitRenderActionFlags *)flags frames:(UInt32)frames
                   buffers:(AudioBufferList *)buffers
{
    if (frames == 0) {
        return noErr;
    }
    if (!HasPlanarStereoBuffers(buffers, frames)) {
        return kAudioUnitErr_FormatNotSupported;
    }
    id<AudioPipelineDelegate> delegate = nil;
    if (atomic_load_explicit(&_forwardAudio, memory_order_acquire)) {
        delegate = _delegate;
    }
    if (delegate) {
        [delegate audioPipelineRenderLeft:buffers->mBuffers[0].mData right:buffers->mBuffers[1].mData frames:frames];
    } else {
        memset(buffers->mBuffers[0].mData, 0, frames * sizeof(float));
        memset(buffers->mBuffers[1].mData, 0, frames * sizeof(float));
        *flags |= kAudioUnitRenderAction_OutputIsSilence;
    }
    return noErr;
}

- (NSString *)rateErrorForExpectedRate:(Float64)expected
{
    Float64 captureRate = 0;
    Float64 outputRate = 0;
    if (ReadProperty(_virtualDevice, &NominalRate, sizeof(captureRate), &captureRate) != noErr ||
        ReadProperty(_outputDevice, &NominalRate, sizeof(outputRate), &outputRate) != noErr) {
        return @"Could not read both sample rates. Reconnect or select your output, verify Going Zero Device "
                "is installed, then Retry.";
    }
    if (captureRate != outputRate || (captureRate != 44100 && captureRate != 48000)) {
        return [NSString stringWithFormat:@"Going Zero Device is at %g Hz and your output is at %g Hz. %@",
                captureRate, outputRate, MatchRates];
    }
    if (expected != 0 && captureRate != expected) {
        return [@"The devices changed sample rate during setup. " stringByAppendingString:MatchRates];
    }
    _sampleRate = captureRate;
    return nil;
}

- (void)removeObservers
{
    ++_observationGeneration;
    dispatch_queue_t main = dispatch_get_main_queue();
    if (_devicesListener) {
        AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &DeviceList, main, _devicesListener);
        _devicesListener = nil;
    }
    if (_captureRateListener) {
        AudioObjectRemovePropertyListenerBlock(_virtualDevice, &NominalRate, main, _captureRateListener);
        _captureRateListener = nil;
    }
    if (_outputRateListener) {
        AudioObjectRemovePropertyListenerBlock(_outputDevice, &NominalRate, main, _outputRateListener);
        _outputRateListener = nil;
    }
    if (_volumeListener) {
        AudioObjectRemovePropertyListenerBlock(_virtualDevice, &MasterVolume, main, _volumeListener);
        _volumeListener = nil;
    }
}

- (BOOL)observeDevices
{
    dispatch_queue_t main = dispatch_get_main_queue();
    __weak VADAudioEngine *weakSelf = self;
    const NSUInteger generation = _observationGeneration;
    AudioObjectPropertyListenerBlock rate = ^(UInt32 count __unused, const AudioObjectPropertyAddress *addresses __unused) {
        [weakSelf rateDidChange:generation];
    };
    AudioObjectPropertyListenerBlock volume = ^(UInt32 count __unused, const AudioObjectPropertyAddress *addresses __unused) {
        [weakSelf volumeDidChange:generation];
    };
    if (AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &DeviceList, main, rate) != noErr) {
        return NO;
    }
    _devicesListener = rate;
    if (AudioObjectAddPropertyListenerBlock(_virtualDevice, &NominalRate, main, rate) != noErr) {
        return NO;
    }
    _captureRateListener = rate;
    if (AudioObjectAddPropertyListenerBlock(_outputDevice, &NominalRate, main, rate) != noErr) {
        return NO;
    }
    _outputRateListener = rate;
    // Master volume is optional on hardware that exposes only per-channel controls.
    if (AudioObjectAddPropertyListenerBlock(_virtualDevice, &MasterVolume, main, volume) == noErr) {
        _volumeListener = volume;
    }
    return YES;
}

- (void)stopUnits
{
    atomic_store_explicit(&_forwardAudio, false, memory_order_release);
    if (_captureUnit) {
        AudioOutputUnitStop(_captureUnit);
    }
    if (_renderUnit) {
        AudioOutputUnitStop(_renderUnit);
    }
    DisposeHALUnit(&_captureUnit);
    DisposeHALUnit(&_renderUnit);
}

- (BOOL)restoreOwnedRoute
{
    if (!_ownsRoute) {
        return YES;
    }
    // The initial output is a fallback for raw playback only, never for processing.
    AudioDeviceID target = IsAvailableOutput(_outputDevice) ? _outputDevice : _initialOutput;
    BOOL canRestore = target != _virtualDevice && IsAvailableOutput(target);
    // Check only when restoring, not when the user changes outputs during playback.
    AudioDeviceID current = kAudioObjectUnknown;
    if (ReadProperty(kAudioObjectSystemObject, &DefaultOutput, sizeof(current), &current) != noErr) {
        return NO;
    }
    if (current != _virtualDevice) {
        _ownsRoute = NO;
        return YES;
    }
    if (!canRestore) {
        return NO;
    }
    if (AudioObjectSetPropertyData(kAudioObjectSystemObject, &DefaultOutput, 0, NULL,
                                   sizeof(target), &target) != noErr) {
        return NO;
    }
    _ownsRoute = NO;
    return YES;
}

- (void)fail:(NSString *)message
{
    _active = NO;
    [self stopUnits];
    [self removeObservers];
    if (![self restoreOwnedRoute]) {
        message = [message stringByAppendingString:
                   @" Could not restore direct playback. Select an output in System Settings → Sound."];
    }
    [_delegate audioPipelineDidFail:message];
}

- (void)start
{
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self start]; });
        return;
    }
    if (_active) {
        return;
    }

    if (![self restoreOwnedRoute]) {
        [self fail:SelectOutput];
        return;
    }
    _virtualDevice = FindVirtualDevice();
    if (_virtualDevice == kAudioObjectUnknown) {
        [self fail:@"Going Zero Device was not found. Install or reinstall the Going Zero driver, then Retry."];
        return;
    }

    _outputDevice = kAudioObjectUnknown;
    if (ReadProperty(kAudioObjectSystemObject, &DefaultOutput, sizeof(_outputDevice), &_outputDevice) != noErr ||
        _outputDevice == _virtualDevice || !IsAvailableOutput(_outputDevice)) {
        [self fail:SelectOutput];
        return;
    }
    if (_initialOutput == kAudioObjectUnknown) {
        _initialOutput = _outputDevice;
    }
    _active = YES;
    [self configureAndStart];
}

- (void)configureAndStart
{
    NSString *error = [self rateErrorForExpectedRate:0];
    if (error) {
        [self fail:error];
        return;
    }

    const Float64 rate = _sampleRate;
    OSStatus status = CreateHALUnit(&_captureUnit, _virtualDevice, YES);
    if (status == noErr) {
        status = CreateHALUnit(&_renderUnit, _outputDevice, NO);
    }
    if (status != noErr) {
        [self fail:[NSString stringWithFormat:@"Could not open the audio devices (%d). Reconnect or select your "
                    "output and verify the Going Zero driver is installed, then Retry.", (int)status]];
        return;
    }
    if (![self validateNativeRate:rate]) {
        return;
    }

    RequestLowLatencyPeriod(_virtualDevice);
    RequestLowLatencyPeriod(_outputDevice);
    const AURenderCallbackStruct capture = { Capture, (__bridge void *)self };
    const AURenderCallbackStruct render = { Render, (__bridge void *)self };
    status = SetClientFormat(_captureUnit, YES, rate);
    if (status == noErr) {
        status = SetClientFormat(_renderUnit, NO, rate);
    }
    if (status == noErr) {
        status = AudioUnitSetProperty(_captureUnit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global,
                                      0, &capture, sizeof(capture));
    }
    if (status == noErr) {
        status = AudioUnitSetProperty(_renderUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input,
                                      0, &render, sizeof(render));
    }
    if (status == noErr) {
        status = AudioUnitInitialize(_captureUnit);
    }
    if (status == noErr) {
        status = AudioUnitInitialize(_renderUnit);
    }
    if (status != noErr) {
        [self fail:[NSString stringWithFormat:@"Could not configure stereo audio (%d). %@", (int)status, SelectOutput]];
        return;
    }
    if (![self observeDevices]) {
        [self fail:@"Could not monitor the audio devices. Reconnect your output and verify Going Zero Device "
                   "is installed, then Retry."];
        return;
    }
    if (![self readyAtRate:rate]) {
        return;
    }

    // The delegate may synchronously shut down in response to configuration.
    const NSUInteger generation = _observationGeneration;
    [_delegate audioPipelineDidConfigureSampleRate:rate];
    if (!_active || generation != _observationGeneration) {
        return;
    }

    status = AudioOutputUnitStart(_renderUnit);
    if (status != noErr) {
        [self fail:[NSString stringWithFormat:@"Could not start playback (%d). %@", (int)status, SelectOutput]];
        return;
    }
    status = AudioOutputUnitStart(_captureUnit);
    if (status != noErr) {
        [self fail:[NSString stringWithFormat:@"Could not start reading from Going Zero Device (%d). "
                    "Check Going Zero's microphone permission in System Settings → Privacy & Security, "
                    "verify the driver is installed, then Retry.", (int)status]];
        return;
    }
    if (![self readyAtRate:rate]) {
        return;
    }
    if (!_ownsRoute) {
        CopyMasterVolume(_outputDevice, _virtualDevice);
        if (![self readyAtRate:rate]) {
            return;
        }
        status = AudioObjectSetPropertyData(kAudioObjectSystemObject, &DefaultOutput, 0, NULL,
                                            sizeof(_virtualDevice), &_virtualDevice);
        if (status != noErr) {
            [self fail:[NSString stringWithFormat:@"Could not route sound to Going Zero Device (%d). Verify "
                        "the driver in Audio MIDI Setup or reinstall it, then Retry.", (int)status]];
            return;
        }
        _ownsRoute = YES;
    }
    if ([self readyAtRate:rate]) {
        atomic_store_explicit(&_forwardAudio, true, memory_order_release);
    }
}

- (BOOL)validateNativeRate:(Float64)rate
{
    if (HasNativeStereoRate(_captureUnit, YES, rate) && HasNativeStereoRate(_renderUnit, NO, rate)) {
        return YES;
    }
    [self fail:[@"The devices did not expose stereo hardware formats at the selected rate. "
                 stringByAppendingString:MatchRates]];
    return NO;
}

- (BOOL)readyAtRate:(Float64)rate
{
    NSString *error = [self rateErrorForExpectedRate:rate];
    if (error) {
        [self fail:error];
        return NO;
    }
    return [self validateNativeRate:rate];
}

- (void)rateDidChange:(NSUInteger)generation
{
    if (!_active || generation != _observationGeneration) {
        return;
    }
    Float64 previousRate = _sampleRate;
    NSString *error = nil;
    if (!IsAvailableOutput(_outputDevice)) {
        error = [@"The playback device was disconnected. " stringByAppendingString:SelectOutput];
    }
    if (!error && !IsAvailableOutput(_virtualDevice)) {
        error = @"Going Zero Device is no longer available. Reinstall the Going Zero driver, then Retry.";
    }
    if (!error) {
        error = [self rateErrorForExpectedRate:0];
    }
    if (error) {
        [self fail:error];
    } else if (_sampleRate != previousRate) {
        [self stopUnits];
        [self removeObservers];
        [self configureAndStart];
    } else {
        [self validateNativeRate:previousRate];
    }
}

- (void)volumeDidChange:(NSUInteger)generation
{
    if (_active && _ownsRoute && generation == _observationGeneration) {
        CopyMasterVolume(_virtualDevice, _outputDevice);
    }
}

- (void)shutdown
{
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self shutdown]; });
        return;
    }
    _active = NO;
    [self stopUnits];
    [self removeObservers];
    if (![self restoreOwnedRoute]) {
        NSLog(@"Going Zero could not restore direct playback. %@", SelectOutput);
    }
}

@end

#endif
