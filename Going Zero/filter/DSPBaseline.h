#pragma once

// Effects use fixed 48 kHz tuning. Audio device rate changes do not alter
// existing sample data, frame positions, or effect parameters.
enum {
    DSPBaselineSampleRate = 48000,
    DSPLegacySampleRate = 44100,
    // Fixed scratch capacity in the common callback; independent of sample rate.
    DSPMaxCallbackFrames = 1024
};

// For frame counts that represented durations in the original 44.1 kHz DSP.
// Do not use this for callback capacities or interpolation safety margins.
#define DSPBaselineFrames(legacyFrames) \
    (((legacyFrames) * (long long)DSPBaselineSampleRate + DSPLegacySampleRate / 2) / DSPLegacySampleRate)
