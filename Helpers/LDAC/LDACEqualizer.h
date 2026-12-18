#ifndef LDAC_EQUALIZER_H
#define LDAC_EQUALIZER_H

// An equalizer for LDAC audio, applied before encoding, for headphones that switch their own
// equalizer off while they play LDAC. A curve is a set of bands: a level in dB at a centre
// frequency, plus an optional Clear Bass level, which is modelled as a low shelf because the
// headphones don't report how their own Clear Bass works. Each band is a peaking filter, and the
// filter gains are tuned so the combined response meets every band's level at its centre.
// The whole curve is lowered by its largest boost, so it never raises a frequency above the
// input level, and a flat curve passes the audio through unchanged.

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define LDAC_EQUALIZER_MAX_BANDS 12
#define LDAC_EQUALIZER_MAX_DB 12.0
#define LDAC_EQUALIZER_BAND_Q 1.1
#define LDAC_EQUALIZER_SHELF_HZ 100.0
#define LDAC_EQUALIZER_SHELF_CHECK_HZ 40.0
#define LDAC_EQUALIZER_FLUSH 1e-15

typedef struct {
    int count;
    double hz[LDAC_EQUALIZER_MAX_BANDS];  // 0 is Clear Bass.
    double db[LDAC_EQUALIZER_MAX_BANDS];
} LDACEqualizerCurve;

typedef struct {
    double b0, b1, b2, a1, a2;
} LDACEqualizerBiquad;

typedef struct {
    int count;  // 0 passes audio through untouched.
    double preGain, preGainDB;
    LDACEqualizerBiquad filters[LDAC_EQUALIZER_MAX_BANDS];
    double state[LDAC_EQUALIZER_MAX_BANDS][2][2];
} LDACEqualizerBank;

typedef struct {
    double sampleRate;
    LDACEqualizerCurve curve;  // The most recently requested curve.
    LDACEqualizerBank active, incoming, pending;
    uint32_t fadeFrames, fadeRemaining, pendingFadeFrames;
    bool hasPending;
} LDACEqualizer;

static inline bool LDACEqualizerParse(const char *text, LDACEqualizerCurve *curve) {
    if (!text || !curve) return false;
    LDACEqualizerCurve parsed = {0};
    if (!strcmp(text, "off")) {
        *curve = parsed;
        return true;
    }
    const char *cursor = text;
    while (*cursor) {
        while (*cursor == ' ') cursor++;
        if (!*cursor) break;
        if (parsed.count == LDAC_EQUALIZER_MAX_BANDS) return false;
        double hz;
        if (!strncmp(cursor, "bass=", 5)) {
            hz = 0;
            cursor += 5;
        } else {
            char *end;
            hz = strtod(cursor, &end);
            if (end == cursor || *end != '=' || !isfinite(hz) || hz < 20 || hz > 24000) return false;
            cursor = end + 1;
        }
        char *end;
        double db = strtod(cursor, &end);
        if (end == cursor || (*end && *end != ' ') || !isfinite(db) || fabs(db) > LDAC_EQUALIZER_MAX_DB) return false;
        for (int band = 0; band < parsed.count; band++) if (parsed.hz[band] == hz) return false;
        parsed.hz[parsed.count] = hz;
        parsed.db[parsed.count++] = db;
        cursor = end;
    }
    if (!parsed.count) return false;
    *curve = parsed;
    return true;
}

static inline LDACEqualizerBiquad LDACEqualizerFilter(double hz, double db, double sampleRate) {
    double a = pow(10, db / 40);
    bool shelf = hz == 0;
    double centre = fmin(shelf ? LDAC_EQUALIZER_SHELF_HZ : hz, sampleRate * 0.45);
    double w0 = 2 * M_PI * centre / sampleRate, cosine = cos(w0), sine = sin(w0);
    double b0, b1, b2, a0, a1, a2;
    if (shelf) {
        double alpha = sine / 2 * sqrt(2), root = 2 * sqrt(a) * alpha;
        b0 = a * ((a + 1) - (a - 1) * cosine + root);
        b1 = 2 * a * ((a - 1) - (a + 1) * cosine);
        b2 = a * ((a + 1) - (a - 1) * cosine - root);
        a0 = (a + 1) + (a - 1) * cosine + root;
        a1 = -2 * ((a - 1) + (a + 1) * cosine);
        a2 = (a + 1) + (a - 1) * cosine - root;
    } else {
        double alpha = sine / (2 * LDAC_EQUALIZER_BAND_Q);
        b0 = 1 + alpha * a;
        b1 = -2 * cosine;
        b2 = 1 - alpha * a;
        a0 = 1 + alpha / a;
        a1 = -2 * cosine;
        a2 = 1 - alpha / a;
    }
    return (LDACEqualizerBiquad){b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0};
}

static inline double LDACEqualizerFilterDB(LDACEqualizerBiquad filter, double hz, double sampleRate) {
    double w = 2 * M_PI * hz / sampleRate, c1 = cos(w), s1 = sin(w), c2 = cos(2 * w), s2 = sin(2 * w);
    double nr = filter.b0 + filter.b1 * c1 + filter.b2 * c2, ni = -(filter.b1 * s1 + filter.b2 * s2);
    double dr = 1 + filter.a1 * c1 + filter.a2 * c2, di = -(filter.a1 * s1 + filter.a2 * s2);
    return 10 * log10((nr * nr + ni * ni) / (dr * dr + di * di));
}

static inline double LDACEqualizerBankDB(const LDACEqualizerBank *bank, double hz, double sampleRate) {
    double db = bank->preGainDB;
    for (int band = 0; band < bank->count; band++) db += LDACEqualizerFilterDB(bank->filters[band], hz, sampleRate);
    return db;
}

static inline LDACEqualizerBank LDACEqualizerMakeBank(const LDACEqualizerCurve *curve, double sampleRate) {
    LDACEqualizerBank bank;
    memset(&bank, 0, sizeof(bank));
    bank.preGain = 1;
    bool flat = true;
    for (int band = 0; band < curve->count; band++) flat &= curve->db[band] == 0;
    if (flat) return bank;
    bank.count = curve->count;
    double gains[LDAC_EQUALIZER_MAX_BANDS], checks[LDAC_EQUALIZER_MAX_BANDS];
    for (int band = 0; band < bank.count; band++) {
        gains[band] = curve->db[band];
        checks[band] = curve->hz[band] ? fmin(curve->hz[band], sampleRate * 0.45) : LDAC_EQUALIZER_SHELF_CHECK_HZ;
    }
    // Neighbouring bands overlap, so adjust each filter until the combined response meets every
    // band's level at its centre.
    for (int round = 0; round < 40; round++) {
        for (int band = 0; band < bank.count; band++)
            bank.filters[band] = LDACEqualizerFilter(curve->hz[band], gains[band], sampleRate);
        double largestError = 0;
        for (int band = 0; band < bank.count; band++) {
            double error = curve->db[band] - LDACEqualizerBankDB(&bank, checks[band], sampleRate);
            largestError = fmax(largestError, fabs(error));
            gains[band] = fmax(-2 * LDAC_EQUALIZER_MAX_DB, fmin(2 * LDAC_EQUALIZER_MAX_DB, gains[band] + 0.8 * error));
        }
        if (largestError < 0.005) break;
    }
    for (int band = 0; band < bank.count; band++)
        bank.filters[band] = LDACEqualizerFilter(curve->hz[band], gains[band], sampleRate);
    double peak = 0, top = fmin(20000, sampleRate * 0.49);
    for (int step = 0; step <= 1200; step++)
        peak = fmax(peak, LDACEqualizerBankDB(&bank, 20 * pow(top / 20, step / 1200.0), sampleRate));
    for (int band = 0; band < bank.count; band++) peak = fmax(peak, LDACEqualizerBankDB(&bank, checks[band], sampleRate));
    bank.preGainDB = -peak;
    bank.preGain = pow(10, -peak / 20);
    return bank;
}

static inline void LDACEqualizerInit(LDACEqualizer *equalizer, double sampleRate, const LDACEqualizerCurve *curve) {
    memset(equalizer, 0, sizeof(*equalizer));
    equalizer->sampleRate = sampleRate;
    equalizer->curve = *curve;
    equalizer->active = LDACEqualizerMakeBank(curve, sampleRate);
}

// A new sample rate needs new filters, so the curve is rebuilt at once, without a fade.
static inline void LDACEqualizerSetRate(LDACEqualizer *equalizer, double sampleRate) {
    LDACEqualizerCurve curve = equalizer->curve;
    LDACEqualizerInit(equalizer, sampleRate, &curve);
}

// Fades to the curve over fadeFrames. A curve that arrives during a fade waits for it to finish,
// so the output never jumps; only the latest waiting curve is kept.
static inline void LDACEqualizerSetCurve(LDACEqualizer *equalizer, const LDACEqualizerCurve *curve, uint32_t fadeFrames) {
    equalizer->curve = *curve;
    LDACEqualizerBank bank = LDACEqualizerMakeBank(curve, equalizer->sampleRate);
    if (!fadeFrames) {
        equalizer->active = bank;
        equalizer->fadeRemaining = 0;
        equalizer->hasPending = false;
    } else if (equalizer->fadeRemaining) {
        equalizer->pending = bank;
        equalizer->pendingFadeFrames = fadeFrames;
        equalizer->hasPending = true;
    } else {
        equalizer->incoming = bank;
        equalizer->fadeFrames = equalizer->fadeRemaining = fadeFrames;
    }
}

static inline const LDACEqualizerBank *LDACEqualizerTarget(const LDACEqualizer *equalizer) {
    if (equalizer->hasPending) return &equalizer->pending;
    return equalizer->fadeRemaining ? &equalizer->incoming : &equalizer->active;
}

static inline double LDACEqualizerPreGainDB(const LDACEqualizer *equalizer) {
    return LDACEqualizerTarget(equalizer)->preGainDB;
}

static inline double LDACEqualizerResponseDB(const LDACEqualizer *equalizer, double hz) {
    return LDACEqualizerBankDB(LDACEqualizerTarget(equalizer), hz, equalizer->sampleRate);
}

static inline double LDACEqualizerStep(LDACEqualizerBank *bank, int channel, double sample) {
    if (!bank->count) return sample;
    sample *= bank->preGain;
    for (int band = 0; band < bank->count; band++) {
        const LDACEqualizerBiquad *filter = &bank->filters[band];
        double *state = bank->state[band][channel];
        double output = filter->b0 * sample + state[0];
        state[0] = filter->b1 * sample - filter->a1 * output + state[1];
        state[1] = filter->b2 * sample - filter->a2 * output;
        if (fabs(state[0]) < LDAC_EQUALIZER_FLUSH) state[0] = 0;
        if (fabs(state[1]) < LDAC_EQUALIZER_FLUSH) state[1] = 0;
        sample = output;
    }
    return sample;
}

// Processes interleaved stereo in place. Returns false, leaving the samples alone, if any is not finite.
static inline bool LDACEqualizerProcess(LDACEqualizer *equalizer, float *interleaved, uint32_t frames) {
    for (uint32_t sample = 0; sample < frames * 2; sample++) if (!isfinite(interleaved[sample])) return false;
    if (!equalizer->active.count && !equalizer->fadeRemaining) return true;
    for (uint32_t frame = 0; frame < frames; frame++) {
        double weight = equalizer->fadeRemaining
            ? (double)(equalizer->fadeFrames - equalizer->fadeRemaining + 1) / equalizer->fadeFrames : 0;
        for (int channel = 0; channel < 2; channel++) {
            float *sample = &interleaved[frame * 2 + channel];
            double output = LDACEqualizerStep(&equalizer->active, channel, *sample);
            if (equalizer->fadeRemaining) {
                double incoming = LDACEqualizerStep(&equalizer->incoming, channel, *sample);
                output += (incoming - output) * weight;
            }
            *sample = (float)output;
        }
        if (equalizer->fadeRemaining && !--equalizer->fadeRemaining) {
            equalizer->active = equalizer->incoming;
            if (equalizer->hasPending) {
                equalizer->incoming = equalizer->pending;
                equalizer->fadeFrames = equalizer->fadeRemaining = equalizer->pendingFadeFrames;
                equalizer->hasPending = false;
            }
        }
    }
    return true;
}

#endif
