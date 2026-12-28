#include "CBridge.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct DLGain {
    _Atomic float target;
    float current; // 只在实时线程访问
    _Atomic uint64_t callbacks;
    _Atomic float peakIn;
    _Atomic float peakOut;
};

DLGain *dl_gain_create(void) { return calloc(1, sizeof(DLGain)); }
void dl_gain_destroy(DLGain *g) { free(g); }

void dl_gain_set(DLGain *g, float t) {
    atomic_store_explicit(&g->target, t, memory_order_relaxed);
}

uint64_t dl_gain_callbacks(DLGain *g) {
    return atomic_load_explicit(&g->callbacks, memory_order_relaxed);
}

void dl_gain_take_peaks(DLGain *g, float *peakIn, float *peakOut) {
    *peakIn = atomic_exchange_explicit(&g->peakIn, 0, memory_order_relaxed);
    *peakOut = atomic_exchange_explicit(&g->peakOut, 0, memory_order_relaxed);
}

OSStatus dl_gain_ioproc(AudioObjectID device, const AudioTimeStamp *now,
                        const AudioBufferList *input, const AudioTimeStamp *inputTime,
                        AudioBufferList *output, const AudioTimeStamp *outputTime,
                        void *clientData) {
    (void)device; (void)now; (void)inputTime; (void)outputTime;
    DLGain *g = clientData;
    atomic_fetch_add_explicit(&g->callbacks, 1, memory_order_relaxed);

    for (UInt32 b = 0; b < output->mNumberBuffers; b++) {
        if (output->mBuffers[b].mData)
            memset(output->mBuffers[b].mData, 0, output->mBuffers[b].mDataByteSize);
    }
    if (input->mNumberBuffers == 0) return noErr;

    // 设备自带输入时它的流排在前面，tap 永远是最后一个。
    const AudioBuffer *src = &input->mBuffers[input->mNumberBuffers - 1];
    const float *in = src->mData;
    const UInt32 inCh = src->mNumberChannels;
    if (!in || inCh == 0) return noErr;
    const UInt32 inFrames = src->mDataByteSize / (sizeof(float) * inCh);
    if (inFrames == 0) return noErr;

    const float start = g->current;
    const float target = atomic_load_explicit(&g->target, memory_order_relaxed);
    float peakIn = 0, peakOut = 0;
    UInt32 channel = 0;

    for (UInt32 b = 0; b < output->mNumberBuffers; b++) {
        AudioBuffer *dst = &output->mBuffers[b];
        float *out = dst->mData;
        const UInt32 outCh = dst->mNumberChannels;
        if (!out || outCh == 0) continue;
        UInt32 frames = dst->mDataByteSize / (sizeof(float) * outCh);
        if (frames > inFrames) frames = inFrames;
        // 在一个缓冲区内线性过渡，避免调音量时出现爆音。
        const float step = (target - start) / (float)inFrames;

        for (UInt32 c = 0; c < outCh; c++, channel++) {
            UInt32 from = channel;
            if (from >= inCh) {
                if (inCh == 1 && channel < 2) from = 0; // 单声道铺到左右
                else continue;
            }
            float gain = start;
            for (UInt32 f = 0; f < frames; f++) {
                gain += step;
                const float x = in[f * inCh + from];
                const float y = x * gain;
                out[f * outCh + c] = y;
                const float ax = fabsf(x), ay = fabsf(y);
                if (ax > peakIn) peakIn = ax;
                if (ay > peakOut) peakOut = ay;
            }
        }
    }
    g->current = target;

    if (peakIn > atomic_load_explicit(&g->peakIn, memory_order_relaxed))
        atomic_store_explicit(&g->peakIn, peakIn, memory_order_relaxed);
    if (peakOut > atomic_load_explicit(&g->peakOut, memory_order_relaxed))
        atomic_store_explicit(&g->peakOut, peakOut, memory_order_relaxed);
    return noErr;
}
