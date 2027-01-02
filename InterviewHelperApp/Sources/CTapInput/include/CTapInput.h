#ifndef C_TAP_INPUT_H
#define C_TAP_INPUT_H

#include <CoreAudio/CoreAudio.h>
#include <stddef.h>

typedef struct TapInput TapInput;

enum TapInputFault {
    TapInputOK = 0,
    TapInputOverflow = 1,
    TapInputInvalidBuffer = 2,
};

TapInput *TapInputCreate(size_t maximumFrames, size_t planes, UInt32 channelsPerPlane,
                         size_t bytesPerFrame);
void TapInputDestroy(TapInput *input);
void TapInputArm(TapInput *input);
void TapInputDisarm(TapInput *input);
enum TapInputFault TapInputGetFault(const TapInput *input);

// The worker owns the returned planes until calling TapInputRelease.
size_t TapInputPeek(const TapInput *input, AudioTimeStamp *time);
const void *TapInputReadPlane(const TapInput *input, size_t plane);
void TapInputRelease(TapInput *input);
unsigned TapInputCallbacksInFlight(const TapInput *input);
OSStatus TapInputRegister(AudioObjectID device, TapInput *input, AudioDeviceIOProcID *token);
OSStatus TapInputIOProc(AudioObjectID device, const AudioTimeStamp *now,
                        const AudioBufferList *buffers, const AudioTimeStamp *inputTime,
                        AudioBufferList *output, const AudioTimeStamp *outputTime, void *context);

#endif
