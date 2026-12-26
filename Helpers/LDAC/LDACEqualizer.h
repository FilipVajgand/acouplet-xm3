#ifndef LDAC_EQUALIZER_H
#define LDAC_EQUALIZER_H

// An equalizer for LDAC audio, applied before encoding, for headphones that switch their own
// equalizer off while they play LDAC. A curve is a set of bands: a level in dB at a centre
// frequency, plus an optional Clear Bass level, which is modelled as a low shelf because the
// headphones don't report how their own Clear Bass works. Each band is a peaking filter, and the
// filter gains are tuned so the combined response meets every band's level at its centre.
// Unless the curve sets its own preamp, the sound is lowered by about as much as the curve would
// make typical music louder. Music has little energy in the high treble, so a boost there turns
// almost nothing down. A look-ahead limiter catches the peaks that still go over full scale.
// A flat curve passes the audio through unchanged.

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define LDAC_EQUALIZER_MAX_BANDS 31
#define LDAC_EQUALIZER_MAX_DB 12.0
#define LDAC_EQUALIZER_BAND_Q 1.1
#define LDAC_EQUALIZER_MIN_Q 1.0
#define LDAC_EQUALIZER_MAX_Q 10.0
#define LDAC_EQUALIZER_SPACED_WIDTH 1.44  // Relative to the spacing.
#define LDAC_EQUALIZER_MIN_SPACED_Q 0.5
#define LDAC_EQUALIZER_MIN_PREAMP_DB -24.0
#define LDAC_EQUALIZER_MAX_PREAMP_DB 12.0
#define LDAC_EQUALIZER_SHELF_HZ 100.0
#define LDAC_EQUALIZER_SHELF_CHECK_HZ 40.0
#define LDAC_EQUALIZER_FLUSH 1e-15
#define LDAC_EQUALIZER_CEILING 0.99
#define LDAC_EQUALIZER_LOOK_AHEAD_SECONDS 0.0015
#define LDAC_EQUALIZER_MAX_LOOK_AHEAD 160
#define LDAC_EQUALIZER_RELEASE_SECONDS 0.15

typedef struct {
    int count;
    double hz[LDAC_EQUALIZER_MAX_BANDS];  // 0 is Clear Bass.
    double db[LDAC_EQUALIZER_MAX_BANDS];
    double q;  // The width of every band's filter; 0 is LDAC_EQUALIZER_BAND_Q.
    bool spacedQ;  // Whether each band's width follows from the distance to its neighbours instead.
    bool manualPreamp;
    double preampDB;
} LDACEqualizerCurve;

typedef struct {
    double b0, b1, b2, a1, a2;
} LDACEqualizerBiquad;

// Holds the sound back by the look-ahead, so the level is already down when a peak comes out.
typedef struct {
    uint32_t length;  // 0 for a curve that cannot go over full scale, which adds no delay.
    uint32_t position, holding;
    double release, gain, sum;
    double delay[LDAC_EQUALIZER_MAX_LOOK_AHEAD][2];
    double needed[LDAC_EQUALIZER_MAX_LOOK_AHEAD], gains[LDAC_EQUALIZER_MAX_LOOK_AHEAD];
} LDACEqualizerLimiter;

typedef struct {
    int count;  // 0 is a flat curve, which only applies the preamp.
    double preGain, preGainDB;
    double peakDB;  // The highest point of the response, with the preamp.
    LDACEqualizerLimiter limiter;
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

// Reads "off", or bands as "HZ=DB" and "bass=DB", with an optional "preamp=DB" and "q=Q" or "q=auto".
static inline bool LDACEqualizerParse(const char *text, LDACEqualizerCurve *curve) {
    if (!text || !curve) return false;
    LDACEqualizerCurve parsed = {.q = LDAC_EQUALIZER_BAND_Q};
    bool hasQ = false;
    if (!strcmp(text, "off")) {
        *curve = parsed;
        return true;
    }
    const char *cursor = text;
    while (*cursor) {
        while (*cursor == ' ') cursor++;
        if (!*cursor) break;
        bool preamp = !strncmp(cursor, "preamp=", 7), q = !strncmp(cursor, "q=", 2);
        if (preamp || q) {
            if (preamp ? parsed.manualPreamp : hasQ) return false;
            cursor += preamp ? 7 : 2;
            if (q && !strncmp(cursor, "auto", 4) && (!cursor[4] || cursor[4] == ' ')) {
                hasQ = parsed.spacedQ = true;
                cursor += 4;
                continue;
            }
            char *end;
            double value = strtod(cursor, &end);
            if (end == cursor || (*end && *end != ' ') || !isfinite(value)
                || value < (preamp ? LDAC_EQUALIZER_MIN_PREAMP_DB : LDAC_EQUALIZER_MIN_Q)
                || value > (preamp ? LDAC_EQUALIZER_MAX_PREAMP_DB : LDAC_EQUALIZER_MAX_Q)) return false;
            if (preamp) {
                parsed.manualPreamp = true;
                parsed.preampDB = value;
            } else {
                hasQ = true;
                parsed.q = value;
            }
            cursor = end;
            continue;
        }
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

static inline LDACEqualizerBiquad LDACEqualizerFilter(double hz, double db, double q, double sampleRate) {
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
        double alpha = sine / (2 * q);
        b0 = 1 + alpha * a;
        b1 = -2 * cosine;
        b2 = 1 - alpha * a;
        a0 = 1 + alpha / a;
        a1 = -2 * cosine;
        a2 = 1 - alpha / a;
    }
    return (LDACEqualizerBiquad){b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0};
}

// The combined level of the filters and the preamp at a frequency.
static inline double LDACEqualizerBankDB(const LDACEqualizerBank *bank, double hz, double sampleRate) {
    double w = 2 * M_PI * hz / sampleRate, c1 = cos(w), s1 = sin(w), c2 = 2 * c1 * c1 - 1, s2 = 2 * s1 * c1, power = 1;
    for (int band = 0; band < bank->count; band++) {
        LDACEqualizerBiquad filter = bank->filters[band];
        double nr = filter.b0 + filter.b1 * c1 + filter.b2 * c2, ni = -(filter.b1 * s1 + filter.b2 * s2);
        double dr = 1 + filter.a1 * c1 + filter.a2 * c2, di = -(filter.a1 * s1 + filter.a2 * s2);
        power *= (nr * nr + ni * ni) / (dr * dr + di * di);
    }
    return bank->preGainDB + 10 * log10(power);
}

// Roughly how the energy of recorded music is spread, per octave: level through the bass, falling
// slowly through the middle and faster above 4 kHz.
static inline double LDACEqualizerMusicDB(double hz) {
    if (hz < 50) return -9 * log2(50 / hz);
    if (hz < 125) return 0;
    if (hz < 4000) return -2 * log2(hz / 125);
    return -10 - 6 * log2(hz / 4000);
}

static inline void LDACEqualizerStartLimiter(LDACEqualizerLimiter *limiter, double sampleRate) {
    memset(limiter, 0, sizeof(*limiter));
    double length = round(sampleRate * LDAC_EQUALIZER_LOOK_AHEAD_SECONDS);
    limiter->length = (uint32_t)fmax(1, fmin(LDAC_EQUALIZER_MAX_LOOK_AHEAD, length));
    limiter->release = 1 - exp(-1 / (LDAC_EQUALIZER_RELEASE_SECONDS * sampleRate));
    limiter->gain = 1;
    limiter->sum = limiter->length;
    for (uint32_t index = 0; index < limiter->length; index++) limiter->needed[index] = limiter->gains[index] = 1;
}

// The filter width for each band. A spaced band reaches about halfway to its neighbours, so that equal
// levels join up into an even response. Next to a close neighbour it stays narrow, whatever is on its
// other side: filters that overlap a lot work against each other.
static inline void LDACEqualizerWidths(const LDACEqualizerCurve *curve, double *q) {
    for (int band = 0; band < curve->count; band++) {
        q[band] = curve->q ? curve->q : LDAC_EQUALIZER_BAND_Q;
        if (!curve->spacedQ || !curve->hz[band]) continue;
        double below = INFINITY, above = INFINITY;
        for (int other = 0; other < curve->count; other++) {
            if (!curve->hz[other] || other == band) continue;
            double octaves = log2(curve->hz[other] / curve->hz[band]);
            if (octaves < 0) below = fmin(below, -octaves);
            else above = fmin(above, octaves);
        }
        double nearest = fmin(below, above), farthest = fmax(below, above);
        if (isinf(nearest)) continue;
        double spacing = isinf(farthest) ? nearest : fmin((nearest + farthest) / 2, 2 * nearest);
        double width = LDAC_EQUALIZER_SPACED_WIDTH * spacing;
        q[band] = fmax(LDAC_EQUALIZER_MIN_SPACED_Q, 1 / (2 * sinh(M_LN2 / 2 * width)));
    }
}

static inline LDACEqualizerBank LDACEqualizerMakeBank(const LDACEqualizerCurve *curve, double sampleRate) {
    LDACEqualizerBank bank;
    memset(&bank, 0, sizeof(bank));
    bank.preGain = 1;
    if (curve->manualPreamp) {
        bank.peakDB = bank.preGainDB = curve->preampDB;
        bank.preGain = pow(10, curve->preampDB / 20);
    }
    bool flat = true;
    for (int band = 0; band < curve->count; band++) flat &= curve->db[band] == 0;
    if (flat) {
        if (bank.peakDB > 0) LDACEqualizerStartLimiter(&bank.limiter, sampleRate);
        return bank;
    }
    bank.preGainDB = 0;
    bank.count = curve->count;
    double q[LDAC_EQUALIZER_MAX_BANDS], gains[LDAC_EQUALIZER_MAX_BANDS], checks[LDAC_EQUALIZER_MAX_BANDS];
    LDACEqualizerWidths(curve, q);
    for (int band = 0; band < bank.count; band++) {
        gains[band] = curve->db[band];
        checks[band] = curve->hz[band] ? fmin(curve->hz[band], sampleRate * 0.45) : LDAC_EQUALIZER_SHELF_CHECK_HZ;
    }
    // Neighbouring bands overlap, so adjust each filter until the combined response meets every
    // band's level at its centre. The more the bands overlap, the more a change to one moves the
    // others, so the steps get smaller; steps that are too large would make the gains run away.
    double overlap = 1;
    for (int band = 0; band < bank.count; band++) bank.filters[band] = LDACEqualizerFilter(curve->hz[band], 1, q[band], sampleRate);
    for (int band = 0; band < bank.count; band++) overlap = fmax(overlap, LDACEqualizerBankDB(&bank, checks[band], sampleRate));
    double step = fmin(0.8, 1.2 / overlap);
    for (int round = 0; round < 60; round++) {
        for (int band = 0; band < bank.count; band++)
            bank.filters[band] = LDACEqualizerFilter(curve->hz[band], gains[band], q[band], sampleRate);
        double largestError = 0;
        for (int band = 0; band < bank.count; band++) {
            double error = curve->db[band] - LDACEqualizerBankDB(&bank, checks[band], sampleRate);
            largestError = fmax(largestError, fabs(error));
            gains[band] = fmax(-2 * LDAC_EQUALIZER_MAX_DB, fmin(2 * LDAC_EQUALIZER_MAX_DB, gains[band] + step * error));
        }
        if (largestError < 0.005) break;
    }
    for (int band = 0; band < bank.count; band++)
        bank.filters[band] = LDACEqualizerFilter(curve->hz[band], gains[band], q[band], sampleRate);
    double peak = -INFINITY, music = 0, louder = 0, top = fmin(20000, sampleRate * 0.49);
    for (int step = 0; step <= 600; step++) {
        double hz = 20 * pow(top / 20, step / 600.0), db = LDACEqualizerBankDB(&bank, hz, sampleRate);
        double power = pow(10, LDACEqualizerMusicDB(hz) / 10);
        peak = fmax(peak, db);
        music += power;
        louder += power * pow(10, db / 10);
    }
    for (int band = 0; band < bank.count; band++) peak = fmax(peak, LDACEqualizerBankDB(&bank, checks[band], sampleRate));
    bank.preGainDB = curve->manualPreamp ? curve->preampDB : -fmax(0, 10 * log10(louder / music));
    bank.preGain = pow(10, bank.preGainDB / 20);
    bank.peakDB = peak + bank.preGainDB;
    if (bank.peakDB > 0) LDACEqualizerStartLimiter(&bank.limiter, sampleRate);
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

// Starts fading to a bank. Filters and limiter carry on from the playing bank where they match, so
// moving one slider doesn't make narrow bass filters start again from silence. A limiter that
// starts empty has to fill up before its bank can be heard.
static inline void LDACEqualizerStartFade(LDACEqualizer *equalizer, const LDACEqualizerBank *bank, uint32_t fadeFrames) {
    const LDACEqualizerBank *active = &equalizer->active;
    equalizer->incoming = *bank;
    equalizer->fadeFrames = equalizer->fadeRemaining = fadeFrames;
    if (bank->count == active->count) memcpy(equalizer->incoming.state, active->state, sizeof(active->state));
    if (bank->limiter.length && active->limiter.length) equalizer->incoming.limiter = active->limiter;
    else equalizer->fadeRemaining += bank->limiter.length;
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
        LDACEqualizerStartFade(equalizer, &bank, fadeFrames);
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

static inline void LDACEqualizerLimit(LDACEqualizerLimiter *limiter, double frame[2]) {
    uint32_t position = limiter->position, length = limiter->length;
    double level = fmax(fabs(frame[0]), fabs(frame[1]));
    double needed = level > LDAC_EQUALIZER_CEILING ? LDAC_EQUALIZER_CEILING / level : 1, lowest = 1;
    limiter->needed[position] = needed;
    if (needed < 1) limiter->holding = length;
    if (limiter->holding) {
        limiter->holding--;
        for (uint32_t index = 0; index < length; index++) lowest = fmin(lowest, limiter->needed[index]);
    }
    double released = limiter->gain + (1 - limiter->gain) * limiter->release;
    limiter->gain = fmin(lowest, released > 0.999999 ? 1 : released);
    // The average over the look-ahead turns each step down into a ramp that ends in time for its peak.
    limiter->sum += limiter->gain - limiter->gains[position];
    limiter->gains[position] = limiter->gain;
    if (!position) {
        limiter->sum = 0;
        for (uint32_t index = 0; index < length; index++) limiter->sum += limiter->gains[index];
    }
    double gain = limiter->sum / length;
    limiter->delay[position][0] = frame[0];
    limiter->delay[position][1] = frame[1];
    position = position + 1 == length ? 0 : position + 1;
    frame[0] = limiter->delay[position][0] * gain;
    frame[1] = limiter->delay[position][1] * gain;
    limiter->position = position;
}

static inline void LDACEqualizerStep(LDACEqualizerBank *bank, const float *input, double output[2]) {
    for (int channel = 0; channel < 2; channel++) {
        double sample = input[channel] * bank->preGain;
        for (int band = 0; band < bank->count; band++) {
            const LDACEqualizerBiquad *filter = &bank->filters[band];
            double *state = bank->state[band][channel];
            double filtered = filter->b0 * sample + state[0];
            state[0] = filter->b1 * sample - filter->a1 * filtered + state[1];
            state[1] = filter->b2 * sample - filter->a2 * filtered;
            if (fabs(state[0]) < LDAC_EQUALIZER_FLUSH) state[0] = 0;
            if (fabs(state[1]) < LDAC_EQUALIZER_FLUSH) state[1] = 0;
            sample = filtered;
        }
        output[channel] = sample;
    }
    if (bank->limiter.length) LDACEqualizerLimit(&bank->limiter, output);
}

// Processes interleaved stereo in place. Returns false, leaving the samples alone, if any is not finite.
static inline bool LDACEqualizerProcess(LDACEqualizer *equalizer, float *interleaved, uint32_t frames) {
    for (uint32_t sample = 0; sample < frames * 2; sample++) if (!isfinite(interleaved[sample])) return false;
    if (!equalizer->active.count && equalizer->active.preGain == 1 && !equalizer->fadeRemaining) return true;
    for (uint32_t frame = 0; frame < frames; frame++) {
        float *samples = &interleaved[frame * 2];
        double output[2], incoming[2];
        LDACEqualizerStep(&equalizer->active, samples, output);
        if (equalizer->fadeRemaining) {
            LDACEqualizerStep(&equalizer->incoming, samples, incoming);
            double weight = fmax(0, (double)equalizer->fadeFrames - equalizer->fadeRemaining + 1) / equalizer->fadeFrames;
            for (int channel = 0; channel < 2; channel++) output[channel] += (incoming[channel] - output[channel]) * weight;
        }
        for (int channel = 0; channel < 2; channel++) samples[channel] = (float)output[channel];
        if (equalizer->fadeRemaining && !--equalizer->fadeRemaining) {
            equalizer->active = equalizer->incoming;
            if (equalizer->hasPending) {
                equalizer->hasPending = false;
                LDACEqualizerStartFade(equalizer, &equalizer->pending, equalizer->pendingFadeFrames);
            }
        }
    }
    return true;
}

// Works out what a curve does without playing anything: its response at each frequency and its
// highest point, both with the preamp, and the preamp itself. Returns false for an invalid curve.
static inline bool LDACEqualizerDescribe(const char *text, double sampleRate, const double *hz, double *db, int count,
                                         double *preampDB, double *peakDB) {
    LDACEqualizerCurve curve;
    if (!LDACEqualizerParse(text, &curve)) return false;
    LDACEqualizerBank bank = LDACEqualizerMakeBank(&curve, sampleRate);
    for (int index = 0; index < count; index++) db[index] = LDACEqualizerBankDB(&bank, hz[index], sampleRate);
    *preampDB = bank.preGainDB;
    *peakDB = bank.peakDB;
    return true;
}

#endif
