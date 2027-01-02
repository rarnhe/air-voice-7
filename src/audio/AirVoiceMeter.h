#pragma once
#include <math.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>

// Signed little-endian PCM16, mono, 16 kHz. Keep raw audio in the recorder.
typedef struct { unsigned peak, rms; } AVMeter;
static inline AVMeter AVMeasure(const void *data, size_t length) {
    const int16_t *samples = (const int16_t *)data;
    size_t count = length / 2;
    uint64_t sum = 0;
    unsigned peak = 0;
    for (size_t i = 0; i < count; i++) {
        int v = samples[i];
        unsigned a = v < 0 ? -v : v;
        if (a > peak) peak = a;
        sum += a * a;
    }
    return (AVMeter){peak, count ? (unsigned)sqrt((double)sum/count) : 0};
}

static inline const char *AVCheckPCM(size_t length, AVMeter meter) {
    if (length % 2 || length > 1920000) return "invalid PCM length";
    if (length < 6400) return "recording shorter than 200 ms";
    if (meter.peak < 32 || meter.rms < 4) return "silent or near-silent recording";
    return NULL;
}

static inline int AVValidWav(const void *data, size_t bytes, size_t pcm) {
    if (!data || bytes != 44 + pcm || bytes < 44) return 0;
    const unsigned char *p = data;
    uint32_t riff, size;
    memcpy(&riff, p + 4, 4);
    memcpy(&size, p + 40, 4);
    return !memcmp(p, "RIFF", 4) && riff == bytes - 8 &&
        !memcmp(p+8, "WAVEfmt ", 8) && !memcmp(p+36, "data", 4) && size == pcm &&
        !memcmp(p+16, "\x10\0\0\0\1\0\1\0\x80\x3e\0\0\0\x7d\0\0\2\0\x10\0", 20);
}

typedef struct {
    unsigned noiseFloor;
    unsigned speechFrames;
    unsigned silenceFrames;
    unsigned activeFrames;
    uint8_t speechDetected;
    uint8_t ended;
} AVVadState;

static inline int AVVadFeed(AVVadState *v, AVMeter m) {
    if (!v) return 0;
    if (v->ended) return 1;
    if (!v->speechDetected) {
        if (v->noiseFloor == 0U) {
            unsigned nf = m.rms < 240U ? m.rms : 80U;
            if (nf < 40U) nf = 40U;
            if (nf > 600U) nf = 600U;
            v->noiseFloor = nf;
        }
        unsigned thresh = v->noiseFloor * 3U;
        if (thresh < 240U) thresh = 240U;
        if (m.rms >= thresh || m.peak >= 1200U) {
            v->speechFrames++;
            if (v->speechFrames >= 2U) {
                v->speechDetected = 1;
                v->silenceFrames = 0U;
                v->activeFrames = v->speechFrames;
            }
        } else {
            v->speechFrames = 0U;
            unsigned nf = (v->noiseFloor * 7U + m.rms) / 8U;
            if (nf < 40U) nf = 40U;
            if (nf > 600U) nf = 600U;
            v->noiseFloor = nf;
        }
        return 0;
    }
    v->activeFrames++;
    unsigned silThresh = v->noiseFloor * 2U;
    if (silThresh < 160U) silThresh = 160U;
    if (m.rms < silThresh && m.peak < 900U) {
        v->silenceFrames++;
    } else {
        v->silenceFrames = 0U;
    }
    if (v->silenceFrames >= 13U || v->activeFrames >= 550U) {
        v->ended = 1;
        return 1;
    }
    return 0;
}
