#include "CTapInput.h"

#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

#define TAP_SLOT_COUNT 8

_Static_assert(ATOMIC_BOOL_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2,
               "Tap callback atomics must be lock free");

struct TapInput {
    size_t planeStride;
    size_t planeCount;
    UInt32 channelsPerPlane;
    size_t bytesPerFrame;
    atomic_bool accepting;
    atomic_int fault;
    atomic_uint callbacksInFlight;
    atomic_uint readIndex;
    atomic_uint writeIndex;
    AudioTimeStamp timestamps[TAP_SLOT_COUNT];
    size_t sizes[TAP_SLOT_COUNT];
    unsigned char bytes[];
};

TapInput *TapInputCreate(size_t maximumFrames, size_t planes, UInt32 channelsPerPlane,
                         size_t bytesPerFrame) {
    if (!maximumFrames || maximumFrames > 16384 || !planes || planes > 2 ||
        !channelsPerPlane || channelsPerPlane > 2 || !bytesPerFrame || bytesPerFrame > 16) {
        return NULL;
    }
    const size_t stride = maximumFrames * bytesPerFrame;
    TapInput *input = malloc(sizeof(*input) + stride * planes * TAP_SLOT_COUNT);
    if (!input) {
        return NULL;
    }
    // Touch each payload page before the callback. The volatile writes keep
    // the compiler from replacing this with a lazily mapped calloc.
    const size_t payloadSize = stride * planes * TAP_SLOT_COUNT;
    volatile unsigned char *payload = input->bytes;
    for (size_t offset = 0; offset < payloadSize; offset += 4096) {
        payload[offset] = 0;
    }
    payload[payloadSize - 1] = 0;
    input->planeStride = stride;
    input->planeCount = planes;
    input->channelsPerPlane = channelsPerPlane;
    input->bytesPerFrame = bytesPerFrame;
    atomic_init(&input->accepting, false);
    atomic_init(&input->fault, TapInputOK);
    atomic_init(&input->callbacksInFlight, 0);
    atomic_init(&input->readIndex, 0);
    atomic_init(&input->writeIndex, 0);
    return input;
}

void TapInputDestroy(TapInput *input) {
    free(input);
}

void TapInputArm(TapInput *input) {
    atomic_store_explicit(&input->accepting, true, memory_order_release);
}

void TapInputDisarm(TapInput *input) {
    atomic_store_explicit(&input->accepting, false, memory_order_release);
}

enum TapInputFault TapInputGetFault(const TapInput *input) {
    return atomic_load_explicit(&input->fault, memory_order_acquire);
}

static size_t planeOffset(const TapInput *input, unsigned slot, size_t plane) {
    return (slot * input->planeCount + plane) * input->planeStride;
}

size_t TapInputPeek(const TapInput *input, AudioTimeStamp *time) {
    const unsigned read = atomic_load_explicit(&input->readIndex, memory_order_relaxed);
    if (read == atomic_load_explicit(&input->writeIndex, memory_order_acquire)) {
        return 0;
    }
    const unsigned slot = read % TAP_SLOT_COUNT;
    *time = input->timestamps[slot];
    return input->sizes[slot];
}

const void *TapInputReadPlane(const TapInput *input, size_t plane) {
    const unsigned read = atomic_load_explicit(&input->readIndex, memory_order_relaxed);
    return input->bytes + planeOffset(input, read % TAP_SLOT_COUNT, plane);
}

void TapInputRelease(TapInput *input) {
    const unsigned read = atomic_load_explicit(&input->readIndex, memory_order_relaxed);
    atomic_store_explicit(&input->readIndex, read + 1, memory_order_release);
}

unsigned TapInputCallbacksInFlight(const TapInput *input) {
    return atomic_load_explicit(&input->callbacksInFlight, memory_order_acquire);
}

static void writeInput(TapInput *input, const AudioBufferList *buffers, const AudioTimeStamp *inputTime) {
    if (!atomic_load_explicit(&input->accepting, memory_order_acquire) ||
        atomic_load_explicit(&input->fault, memory_order_relaxed) != TapInputOK) {
        return;
    }

    const unsigned write = atomic_load_explicit(&input->writeIndex, memory_order_relaxed);
    const unsigned read = atomic_load_explicit(&input->readIndex, memory_order_acquire);
    if (write - read >= TAP_SLOT_COUNT) {
        atomic_store_explicit(&input->fault, TapInputOverflow, memory_order_release);
        return;
    }
    if (!buffers || buffers->mNumberBuffers != input->planeCount) {
        atomic_store_explicit(&input->fault, TapInputInvalidBuffer, memory_order_release);
        return;
    }
    const size_t bytes = buffers->mBuffers[0].mDataByteSize;
    if (!bytes || bytes > input->planeStride || bytes % input->bytesPerFrame) {
        atomic_store_explicit(&input->fault, TapInputInvalidBuffer, memory_order_release);
        return;
    }

    const unsigned slot = write % TAP_SLOT_COUNT;
    for (size_t plane = 0; plane < input->planeCount; plane++) {
        const AudioBuffer *source = &buffers->mBuffers[plane];
        if (!source->mData || source->mNumberChannels != input->channelsPerPlane ||
            source->mDataByteSize != bytes) {
            atomic_store_explicit(&input->fault, TapInputInvalidBuffer, memory_order_release);
            return;
        }
        memcpy(input->bytes + planeOffset(input, slot, plane), source->mData, bytes);
    }
    input->timestamps[slot] = inputTime ? *inputTime : (AudioTimeStamp){0};
    input->sizes[slot] = bytes;
    atomic_store_explicit(&input->writeIndex, write + 1, memory_order_release);
}

OSStatus TapInputIOProc(AudioObjectID device, const AudioTimeStamp *now,
                        const AudioBufferList *buffers, const AudioTimeStamp *inputTime,
                        AudioBufferList *output, const AudioTimeStamp *outputTime, void *context) {
    TapInput *input = context;
    atomic_fetch_add_explicit(&input->callbacksInFlight, 1, memory_order_relaxed);
    writeInput(input, buffers, inputTime);
    atomic_fetch_sub_explicit(&input->callbacksInFlight, 1, memory_order_release);
    return noErr;
}

OSStatus TapInputRegister(AudioObjectID device, TapInput *input, AudioDeviceIOProcID *token) {
    return AudioDeviceCreateIOProcID(device, TapInputIOProc, input, token);
}
