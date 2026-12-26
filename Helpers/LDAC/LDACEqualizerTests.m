#import <Foundation/Foundation.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "LDACEqualizer.h"

static BOOL Check(BOOL condition, const char *name) {
    printf("EQUALIZER_CHECK name=%s result=%s\n", name, condition ? "PASS" : "FAIL");
    return condition;
}

static LDACEqualizerCurve Curve(const char *text) {
    LDACEqualizerCurve curve;
    if (!LDACEqualizerParse(text, &curve)) {
        printf("EQUALIZER_CHECK name=parse-fixture result=FAIL text=%s\n", text);
        memset(&curve, 0, sizeof(curve));
    }
    return curve;
}

// The WH-1000XM3 reports Bright as Clear Bass -1 and +0, +5, +7, +7, +9 at its five band centres.
static const char *Bright = "bass=-1 400=0 1000=5 2500=7 6300=7 16000=9";
static const char *Relaxed = "bass=-9 400=-3 1000=-1 2500=-3 6300=-5 16000=-8";
static const char *BassBoost = "bass=7 400=0 1000=0 2500=0 6300=0 16000=0";
// All 31 third-octave bands of the graphic equalizer, with the narrow filters it asks for.
static const char *Graphic = "q=3 20=-3.4 25=-3.5 31.5=-3.6 40=-3.5 50=-3.4 63=-3.7 80=-4.4 100=-5.3 125=-5.9 160=-5.2 "
    "200=-3.8 250=-2 315=-0.6 400=-0.5 500=-1.3 630=-0.4 800=0.2 1000=2.8 1250=5.7 1600=5.5 2000=4.7 2500=4 3150=3.6 4000=5 "
    "5000=4.3 6300=3.2 8000=1 10000=0.7 12500=1.1 16000=2.6 20000=4.8";

// Plays a sine through the equalizer the way the media helper does, 128 frames at a time, and
// returns the left channel's level change in dB once the filters have settled.
static double ToneGainDB(LDACEqualizer *equalizer, double hz, double sampleRate) {
    const uint32_t block = 128, settle = (uint32_t)(sampleRate * 0.25), measure = (uint32_t)(sampleRate * 0.25);
    float pcm[256];
    double input = 0, output = 0;
    uint64_t frame = 0;
    while (frame < settle + measure) {
        for (uint32_t index = 0; index < block; index++) {
            float value = (float)(0.25 * sin(2 * M_PI * hz * (double)(frame + index) / sampleRate));
            pcm[index * 2] = pcm[index * 2 + 1] = value;
        }
        float original[256];
        memcpy(original, pcm, sizeof(pcm));
        if (!LDACEqualizerProcess(equalizer, pcm, block)) return NAN;
        for (uint32_t index = 0; index < block; index++, frame++) {
            if (frame < settle) continue;
            input += (double)original[index * 2] * original[index * 2];
            output += (double)pcm[index * 2] * pcm[index * 2];
        }
    }
    return 10 * log10(output / input);
}

static BOOL ParseChecks(void) {
    LDACEqualizerCurve curve;
    BOOL passed = Check(LDACEqualizerParse("off", &curve) && curve.count == 0, "parse-off");
    passed &= Check(LDACEqualizerParse("bass=7 400=0 1000=-5", &curve) && curve.count == 3
                    && curve.hz[0] == 0 && curve.db[0] == 7 && curve.hz[1] == 400 && curve.db[1] == 0
                    && curve.hz[2] == 1000 && curve.db[2] == -5, "parse-curve");
    const char *invalid[] = {"", "bass", "bass=x", "400=", "=3", "400=3 400=4", "bass=1 bass=2", "10=3", "30000=3",
                             "400=13", "400=-13", "400=nan", "400=3 off",
                             "preamp=-3", "q=2", "preamp=-24.1 400=1", "preamp=12.1 400=1", "preamp=x 400=1", "preamp=nan 400=1",
                             "q=10.1 400=1", "q=0.9 400=1", "q= 400=1", "preamp=1 preamp=2 400=1", "q=1 q=2 400=1", "q=auto q=2 400=1", "q=automatic 400=1",
                             "21=1 22=1 23=1 24=1 25=1 26=1 27=1 28=1 29=1 30=1 31=1 32=1 33=1 34=1 35=1 36=1 37=1 38=1 39=1 40=1 "
                             "41=1 42=1 43=1 44=1 45=1 46=1 47=1 48=1 49=1 50=1 51=1 52=1"};
    BOOL rejected = YES;
    for (size_t index = 0; index < sizeof(invalid) / sizeof(*invalid); index++) {
        if (LDACEqualizerParse(invalid[index], &curve)) {
            printf("EQUALIZER_CHECK name=parse-rejects detail=accepted text=\"%s\"\n", invalid[index]);
            rejected = NO;
        }
    }
    passed &= Check(LDACEqualizerParse("400=3 1000=1", &curve) && !curve.manualPreamp && curve.q == LDAC_EQUALIZER_BAND_Q,
                    "parse-defaults-to-automatic-preamp");
    passed &= Check(LDACEqualizerParse("preamp=-6.5 q=4.3 400=3 1000=1", &curve) && curve.count == 2 && curve.manualPreamp
                    && curve.preampDB == -6.5 && curve.q == 4.3 && curve.hz[0] == 400 && curve.db[1] == 1, "parse-preamp-and-q");
    passed &= Check(LDACEqualizerParse(Graphic, &curve) && curve.count == 31, "parse-thirty-one-bands");
    return passed & Check(rejected, "parse-rejects");
}

static BOOL PassThroughChecks(void) {
    BOOL passed = YES;
    const char *flat[] = {"off", "bass=0 400=0 1000=0 2500=0 6300=0 16000=0"};
    for (size_t curveIndex = 0; curveIndex < 2; curveIndex++) {
        LDACEqualizer equalizer;
        LDACEqualizerCurve curve = Curve(flat[curveIndex]);
        LDACEqualizerInit(&equalizer, 48000, &curve);
        float pcm[256], original[256];
        srand(7);
        BOOL identical = YES;
        for (int block = 0; block < 200; block++) {
            for (int index = 0; index < 256; index++) pcm[index] = (float)((double)rand() / RAND_MAX * 2 - 1);
            memcpy(original, pcm, sizeof(pcm));
            identical &= LDACEqualizerProcess(&equalizer, pcm, 128) && !memcmp(pcm, original, sizeof(pcm));
        }
        passed &= Check(identical, curveIndex ? "zero-curve-is-bit-identical" : "off-is-bit-identical");
    }
    LDACEqualizer equalizer;
    LDACEqualizerCurve bright = Curve(Bright);
    LDACEqualizerInit(&equalizer, 48000, &bright);
    float pcm[256], original[256];
    for (int index = 0; index < 256; index++) pcm[index] = (float)(0.25 * sin(index * 0.3));
    memcpy(original, pcm, sizeof(pcm));
    passed &= Check(LDACEqualizerProcess(&equalizer, pcm, 128) && memcmp(pcm, original, sizeof(pcm)),
                    "curve-changes-the-signal");
    return passed;
}

static BOOL ResponseChecks(void) {
    const double rates[] = {44100, 48000, 88200, 96000};
    LDACEqualizerCurve bright = Curve(Bright);
    BOOL passed = Check(bright.count == 6, "fixture-curve-has-six-bands");
    for (size_t rateIndex = 0; rateIndex < 4; rateIndex++) {
        double rate = rates[rateIndex];
        LDACEqualizer equalizer;
        LDACEqualizerInit(&equalizer, rate, &bright);
        double preGain = LDACEqualizerPreGainDB(&equalizer);
        BOOL centres = YES, analytic = YES;
        for (int band = 1; band < bright.count; band++) {
            double measured = ToneGainDB(&equalizer, bright.hz[band], rate);
            double expected = bright.db[band] + preGain;
            if (fabs(measured - expected) > 0.5) {
                printf("EQUALIZER_CHECK name=band-centres detail=rate=%.0f hz=%.0f measured=%.3f expected=%.3f\n",
                       rate, bright.hz[band], measured, expected);
                centres = NO;
            }
            if (fabs(LDACEqualizerResponseDB(&equalizer, bright.hz[band]) - measured) > 0.1) analytic = NO;
        }
        char name[64];
        snprintf(name, sizeof(name), "band-centres-match-curve-%.0f", rate);
        passed &= Check(centres, name);
        snprintf(name, sizeof(name), "analytic-response-matches-audio-%.0f", rate);
        passed &= Check(analytic, name);
    }
    LDACEqualizer equalizer;
    LDACEqualizerCurve boost = Curve(BassBoost);
    LDACEqualizerInit(&equalizer, 48000, &boost);
    double lift = ToneGainDB(&equalizer, 40, 48000) - ToneGainDB(&equalizer, 2000, 48000);
    passed &= Check(fabs(lift - 7) < 0.75, "clear-bass-lifts-low-end");
    return passed;
}

static BOOL GraphicChecks(void) {
    const double rates[] = {44100, 48000, 88200, 96000};
    LDACEqualizerCurve graphic = Curve(Graphic);
    BOOL passed = YES;
    for (size_t rateIndex = 0; rateIndex < 4; rateIndex++) {
        double rate = rates[rateIndex];
        LDACEqualizer equalizer;
        LDACEqualizerInit(&equalizer, rate, &graphic);
        double preGain = LDACEqualizerPreGainDB(&equalizer);
        BOOL centres = graphic.count == 31;
        for (int band = 0; band < graphic.count; band++) {
            if (graphic.hz[band] > rate * 0.45) continue;  // 20 kHz is out of reach at 44.1 kHz.
            double measured = ToneGainDB(&equalizer, graphic.hz[band], rate), expected = graphic.db[band] + preGain;
            if (fabs(measured - expected) > 0.2) {
                printf("EQUALIZER_CHECK name=graphic detail=rate=%.0f hz=%.0f measured=%.3f expected=%.3f\n",
                       rate, graphic.hz[band], measured, expected);
                centres = NO;
            }
        }
        char name[64];
        snprintf(name, sizeof(name), "graphic-bands-match-curve-%.0f", rate);
        passed &= Check(centres, name);
    }
    return passed;
}

static double PeakResponseDB(const LDACEqualizer *equalizer) {
    double peak = -INFINITY;
    for (double hz = 20; hz <= 20000; hz *= 1.005) peak = fmax(peak, LDACEqualizerResponseDB(equalizer, hz));
    return peak;
}

// Neighbouring bands overlap, and wide ones overlap a lot. Whatever the sliders say, the filters must
// not add up to more than the sliders ask for.
static BOOL StabilityChecks(void) {
    const double widths[] = {1, 1.4, 2, 3, 4.3, 10};
    BOOL bounded = YES;
    for (size_t width = 0; width < sizeof(widths) / sizeof(*widths); width++) {
        for (int shape = 0; shape < 5; shape++) {
            LDACEqualizerCurve curve = Curve(Graphic);
            curve.q = widths[width];
            for (int band = 0; band < curve.count; band++) {
                double levels[] = {curve.db[band], 12, band % 2 ? -12 : 12, band < 16 ? -12 : 12, band % 4 < 2 ? 12 : -12};
                curve.db[band] = levels[shape];
            }
            LDACEqualizer equalizer;
            LDACEqualizerInit(&equalizer, 48000, &curve);
            double highest = PeakResponseDB(&equalizer) - LDACEqualizerPreGainDB(&equalizer);
            if (highest > 14) {
                printf("EQUALIZER_CHECK name=stability detail=q=%.1f shape=%d highest=%.1f\n", widths[width], shape, highest);
                bounded = NO;
            }
        }
    }
    return Check(bounded, "overlapping-bands-never-run-away");
}

// With q=auto, bands can be anywhere, in any number: each one reaches about halfway to its neighbours.
static BOOL SpacingChecks(void) {
    const char *even[] = {
        "q=auto 60=6 230=6 910=6 3600=6 14000=6",
        "q=auto 31.5=6 63=6 125=6 250=6 500=6 1000=6 2000=6 4000=6 8000=6 16000=6",
        "q=auto 100=6 150=6 225=6 337=6 506=6 759=6 1139=6",
        "q=auto 1000=6 1060=6 1123=6 1191=6 1262=6 1338=6",
    };
    BOOL passed = YES;
    for (size_t index = 0; index < sizeof(even) / sizeof(*even); index++) {
        LDACEqualizerCurve curve = Curve(even[index]);
        if (!curve.count) return NO;
        LDACEqualizer equalizer;
        LDACEqualizerInit(&equalizer, 48000, &curve);
        double low = INFINITY, high = -INFINITY;
        for (double hz = curve.hz[0]; hz <= curve.hz[curve.count - 1]; hz *= 1.01) {
            double level = LDACEqualizerResponseDB(&equalizer, hz) - LDACEqualizerPreGainDB(&equalizer);
            low = fmin(low, level);
            high = fmax(high, level);
        }
        if (low < 4.5 || high > 7) printf("EQUALIZER_CHECK name=spacing detail=curve=%zu low=%.2f high=%.2f\n", index, low, high);
        char name[64];
        snprintf(name, sizeof(name), "equal-levels-leave-no-holes-%d-bands", curve.count);
        passed &= Check(low >= 4.5 && high <= 7, name);
    }
    LDACEqualizer wide, narrow;
    LDACEqualizerCurve curve = Curve("q=auto 250=0 1000=6 4000=0");
    LDACEqualizerInit(&wide, 48000, &curve);
    curve = Curve("q=auto 800=0 1000=6 1250=0");
    LDACEqualizerInit(&narrow, 48000, &curve);
    passed &= Check(LDACEqualizerResponseDB(&wide, 1600) - LDACEqualizerPreGainDB(&wide) > 2.5
                    && LDACEqualizerResponseDB(&narrow, 1600) - LDACEqualizerPreGainDB(&narrow) < 0.5, "neighbours-set-the-width");

    // Any layout the app allows: bands at least a semitone apart, in any order. Levels up to 6 dB are met
    // exactly. Close neighbours at opposite extremes can fall short, but must not run away.
    srand48(7);
    double worst = 0, highest = 0;
    for (int trial = 0; trial < 400; trial++) {
        LDACEqualizerCurve random = Curve("q=auto 1000=1");
        int wanted = 1 + (int)(drand48() * LDAC_EQUALIZER_MAX_BANDS);
        double spread = trial % 3 ? 1 : 0.35;
        random.count = 0;
        for (int attempt = 0; attempt < 400 && random.count < wanted; attempt++) {
            double hz = 20 * pow(1000, drand48() * spread);
            BOOL free = YES;
            for (int band = 0; band < random.count; band++) free &= fabs(log2(hz / random.hz[band])) >= 1 / 12.0;
            if (!free) continue;
            random.hz[random.count] = hz;
            random.db[random.count++] = trial % 2 ? drand48() * 12 - 6 : drand48() < 0.5 ? -12 : 12;
        }
        LDACEqualizer equalizer;
        LDACEqualizerInit(&equalizer, 48000, &random);
        double preGain = LDACEqualizerPreGainDB(&equalizer);
        for (int band = 0; trial % 2 && band < random.count; band++)
            worst = fmax(worst, fabs(LDACEqualizerResponseDB(&equalizer, random.hz[band]) - preGain - random.db[band]));
        highest = fmax(highest, PeakResponseDB(&equalizer) - preGain);
    }
    if (worst > 0.05 || highest > 14) printf("EQUALIZER_CHECK name=spacing detail=worst=%.2f highest=%.2f\n", worst, highest);
    passed &= Check(worst <= 0.05, "any-layout-meets-its-levels");
    return passed & Check(highest <= 14, "any-layout-stays-bounded");
}

static BOOL PreampChecks(void) {
    LDACEqualizer equalizer;
    LDACEqualizerCurve curve = Curve("preamp=-3 q=4.3 1000=6");
    LDACEqualizerInit(&equalizer, 48000, &curve);
    BOOL passed = Check(fabs(ToneGainDB(&equalizer, 1000, 48000) - 3) < 0.05 && fabs(ToneGainDB(&equalizer, 50, 48000) + 3) < 0.05,
                        "manual-preamp-replaces-automatic");
    curve = Curve("preamp=-6 1000=0");
    LDACEqualizerInit(&equalizer, 48000, &curve);
    passed &= Check(fabs(ToneGainDB(&equalizer, 1000, 48000) + 6) < 0.01, "manual-preamp-applies-to-a-flat-curve");
    curve = Curve("preamp=0 1000=0");
    LDACEqualizerInit(&equalizer, 48000, &curve);
    float pcm[256], original[256];
    for (int index = 0; index < 256; index++) pcm[index] = (float)(0.25 * sin(index * 0.3));
    memcpy(original, pcm, sizeof(pcm));
    passed &= Check(LDACEqualizerProcess(&equalizer, pcm, 128) && !memcmp(pcm, original, sizeof(pcm)),
                    "zero-preamp-on-a-flat-curve-is-bit-identical");
    return passed;
}

static BOOL DescribeChecks(void) {
    const double hz[] = {30, 1000, 4000};
    double db[3], preamp = 1, peak = -1;
    BOOL passed = Check(LDACEqualizerDescribe("q=4.3 1000=6", 48000, hz, db, 3, &preamp, &peak) && preamp <= 0 && preamp > -1
                        && fabs(db[1] - preamp - 6) < 0.05 && fabs(db[0] - preamp) < 0.05 && fabs(peak - preamp - 6) < 0.05,
                        "describe-automatic-preamp");
    passed &= Check(LDACEqualizerDescribe("preamp=2 q=4.3 1000=6", 48000, hz, db, 3, &preamp, &peak) && fabs(db[1] - 8) < 0.05
                    && preamp == 2 && fabs(peak - 8) < 0.05, "describe-reports-clipping-peak");
    passed &= Check(LDACEqualizerDescribe("preamp=-4 1000=0", 48000, hz, db, 3, &preamp, &peak) && db[2] == -4 && peak == -4,
                    "describe-flat-curve");
    passed &= Check(!LDACEqualizerDescribe("nonsense", 48000, hz, db, 3, &preamp, &peak), "describe-rejects-invalid-curves");
    LDACEqualizer equalizer;
    LDACEqualizerCurve graphic = Curve(Graphic);
    LDACEqualizerInit(&equalizer, 48000, &graphic);
    BOOL matches = LDACEqualizerDescribe(Graphic, 48000, hz, db, 3, &preamp, &peak);
    for (int index = 0; index < 3; index++) matches &= fabs(db[index] - ToneGainDB(&equalizer, hz[index], 48000)) < 0.05;
    return passed & Check(matches, "describe-matches-the-audio");
}

// Music has little energy in the high treble, so boosting only that must not turn everything else
// down; boosting every band is just a louder signal, which has to be turned down again.
static BOOL HeadroomChecks(void) {
    LDACEqualizer equalizer;
    LDACEqualizerCurve treble = Curve("bass=0 400=0 1000=0 2500=0 6300=0 16000=10"), relaxed = Curve(Relaxed);
    LDACEqualizerInit(&equalizer, 48000, &treble);
    double middle = ToneGainDB(&equalizer, 1000, 48000), high = ToneGainDB(&equalizer, 16000, 48000);
    BOOL passed = Check(middle > -0.5 && middle < 0.5 && high > 9.5, "treble-boost-does-not-turn-the-rest-down");
    LDACEqualizerCurve all = Curve(Graphic);
    for (int band = 0; band < all.count; band++) all.db[band] = 10;
    LDACEqualizerInit(&equalizer, 48000, &all);
    passed &= Check(LDACEqualizerPreGainDB(&equalizer) < -9 && LDACEqualizerPreGainDB(&equalizer) > -10.5,
                    "boosting-every-band-is-turned-down");
    LDACEqualizerCurve bass = Curve("bass=10 400=0 1000=0 2500=0 6300=0 16000=0");
    LDACEqualizerInit(&equalizer, 48000, &bass);
    passed &= Check(LDACEqualizerPreGainDB(&equalizer) < -3 && LDACEqualizerPreGainDB(&equalizer) > -8,
                    "bass-boost-makes-some-room");
    LDACEqualizerInit(&equalizer, 48000, &relaxed);
    passed &= Check(LDACEqualizerPreGainDB(&equalizer) == 0 && PeakResponseDB(&equalizer) <= 0.01
                    && fabs(LDACEqualizerResponseDB(&equalizer, 16000) + 8) < 0.5, "cut-adds-no-attenuation");
    return passed;
}

// Plays a stereo sine, the right channel at half the left's level, and measures the settled output:
// the highest sample, the part of the left channel that is not the sine, and the right's level.
typedef struct { double peak, residualDB, leftDB, rightDB; } LimiterResult;

static LimiterResult PlayTone(LDACEqualizer *equalizer, double hz, double rate, double level, double seconds) {
    LimiterResult result = {0};
    double sine = 0, cosine = 0, sines = 0, cosines = 0, mixed = 0, power = 0, right = 0;
    uint64_t measured = 0, blocks = (uint64_t)(seconds * rate / 128), from = blocks / 2;
    float pcm[256];
    for (uint64_t block = 0; block < blocks; block++) {
        for (int index = 0; index < 128; index++) {
            pcm[index * 2] = (float)(level * sin(2 * M_PI * hz * (double)(block * 128 + index) / rate));
            pcm[index * 2 + 1] = pcm[index * 2] / 2;
        }
        if (!LDACEqualizerProcess(equalizer, pcm, 128)) return (LimiterResult){INFINITY, INFINITY, INFINITY, INFINITY};
        for (int index = 0; index < 128; index++) {
            result.peak = fmax(result.peak, fmax(fabs(pcm[index * 2]), fabs(pcm[index * 2 + 1])));
            if (block < from) continue;
            double phase = 2 * M_PI * hz * (double)(block * 128 + index) / rate, value = pcm[index * 2];
            double s = sin(phase), c = cos(phase);
            sine += value * s; cosine += value * c; power += value * value;
            sines += s * s; cosines += c * c; mixed += s * c;
            right += (double)pcm[index * 2 + 1] * pcm[index * 2 + 1];
            measured++;
        }
    }
    // The best-fitting sine; whatever power it leaves over was added by the equalizer.
    double determinant = sines * cosines - mixed * mixed;
    double a = (sine * cosines - cosine * mixed) / determinant, b = (cosine * sines - sine * mixed) / determinant;
    double fundamental = a * sine + b * cosine;
    result.residualDB = 10 * log10(fmax(power - fundamental, 1e-30) / power);
    result.leftDB = 10 * log10(2 * power / measured);
    result.rightDB = 10 * log10(2 * right / measured);
    return result;
}

static BOOL LimiterChecks(void) {
    const double rates[] = {44100, 48000, 88200, 96000};
    LDACEqualizerCurve boost = Curve("preamp=0 q=4.3 1000=10");
    BOOL passed = YES;
    for (size_t rateIndex = 0; rateIndex < 4; rateIndex++) {
        double rate = rates[rateIndex];
        LDACEqualizer equalizer;
        LDACEqualizerInit(&equalizer, rate, &boost);
        LimiterResult loud = PlayTone(&equalizer, 1000, rate, 1, 2);
        char name[64];
        snprintf(name, sizeof(name), "limiter-keeps-full-scale-%.0f", rate);
        passed &= Check(loud.peak <= 1 && loud.leftDB > -0.5, name);
        snprintf(name, sizeof(name), "limiter-does-not-distort-%.0f", rate);
        passed &= Check(loud.residualDB < -45, name);
        snprintf(name, sizeof(name), "limiter-keeps-stereo-balance-%.0f", rate);
        passed &= Check(fabs(loud.leftDB - loud.rightDB - 20 * log10(2)) < 0.01, name);
        LimiterResult quiet = PlayTone(&equalizer, 1000, rate, 0.1, 3);
        snprintf(name, sizeof(name), "limiter-releases-%.0f", rate);
        passed &= Check(fabs(quiet.leftDB + 10) < 0.05, name);
    }
    LDACEqualizer equalizer;
    LDACEqualizerInit(&equalizer, 48000, &boost);
    LimiterResult bass = PlayTone(&equalizer, 40, 48000, 1, 1);
    passed &= Check(bass.peak <= 1 && bass.residualDB < -60, "limiter-leaves-unboosted-bass-clean");
    // The fixture must be able to see distortion: the same boost without the limiter clips.
    LDACEqualizerInit(&equalizer, 48000, &boost);
    equalizer.active.limiter.length = 0;
    passed &= Check(PlayTone(&equalizer, 1000, 48000, 1, 1).peak > 3, "limiter-fixture-goes-over-without-it");
    // A burst after silence is the hardest attack: nothing before it warns the limiter.
    LDACEqualizerInit(&equalizer, 48000, &boost);
    float pcm[256];
    double peak = 0;
    for (int block = 0; block < 200; block++) {
        for (int index = 0; index < 256; index++)
            pcm[index] = block % 40 < 20 ? 0 : (float)((index / 2 + block * 128) % 48 < 24 ? 1 : -1);
        LDACEqualizerProcess(&equalizer, pcm, 128);
        for (int index = 0; index < 256; index++) peak = fmax(peak, fabs(pcm[index]));
    }
    return passed & Check(peak <= 1 && peak > 0.9, "limiter-catches-sudden-bursts");
}

static BOOL ChannelAndSignalChecks(void) {
    LDACEqualizer equalizer;
    LDACEqualizerCurve bright = Curve(Bright);
    LDACEqualizerInit(&equalizer, 48000, &bright);
    float pcm[256];
    BOOL rightSilent = YES;
    for (int block = 0; block < 100; block++) {
        for (int index = 0; index < 128; index++) {
            pcm[index * 2] = (float)(0.5 * sin(2 * M_PI * 1000 * (block * 128 + index) / 48000.0));
            pcm[index * 2 + 1] = 0;
        }
        LDACEqualizerProcess(&equalizer, pcm, 128);
        for (int index = 0; index < 128; index++) rightSilent &= pcm[index * 2 + 1] == 0;
    }
    BOOL passed = Check(rightSilent, "channels-are-independent");
    BOOL decayed = NO;
    for (int block = 0; block < 4000 && !decayed; block++) {
        memset(pcm, 0, sizeof(pcm));
        LDACEqualizerProcess(&equalizer, pcm, 128);
        decayed = YES;
        for (int index = 0; index < 256; index++) decayed &= pcm[index] == 0;
    }
    passed &= Check(decayed, "silence-decays-to-exact-zero");
    for (int index = 0; index < 256; index++) pcm[index] = 0;
    pcm[17] = NAN;
    passed &= Check(!LDACEqualizerProcess(&equalizer, pcm, 128), "non-finite-input-rejected");
    return passed;
}

static BOOL RateChecks(void) {
    LDACEqualizer equalizer;
    LDACEqualizerCurve bright = Curve(Bright);
    LDACEqualizerInit(&equalizer, 48000, &bright);
    LDACEqualizerSetRate(&equalizer, 96000);
    double preGain = LDACEqualizerPreGainDB(&equalizer);
    BOOL passed = Check(fabs(ToneGainDB(&equalizer, 2500, 96000) - (7 + preGain)) < 0.5, "rate-change-keeps-curve");
    return passed;
}

// Switches curves while a sine plays and returns the largest step between neighbouring samples,
// relative to the largest step a steady sine of the loudest output level could make.
static double SwitchStepRatio(uint32_t fadeFrames, BOOL retarget) {
    const double rate = 48000, hz = 1000;
    LDACEqualizer equalizer;
    LDACEqualizerCurve off = Curve("off"), bright = Curve(Bright), relaxed = Curve(Relaxed);
    LDACEqualizerInit(&equalizer, rate, &off);
    float pcm[256], previous = 0;
    double largestStep = 0, peak = 0;
    for (int block = 0; block < 400; block++) {
        if (block == 100) LDACEqualizerSetCurve(&equalizer, &bright, fadeFrames);
        if (retarget && block == 110) LDACEqualizerSetCurve(&equalizer, &relaxed, fadeFrames);
        for (int index = 0; index < 128; index++)
            pcm[index * 2] = pcm[index * 2 + 1] = (float)(0.5 * sin(2 * M_PI * hz * (block * 128 + index) / rate));
        LDACEqualizerProcess(&equalizer, pcm, 128);
        for (int index = 0; index < 128; index++) {
            if (block || index) largestStep = fmax(largestStep, fabs(pcm[index * 2] - previous));
            previous = pcm[index * 2];
            peak = fmax(peak, fabs(previous));
        }
    }
    return largestStep / (2 * M_PI * hz / rate * peak);
}

// Moves one slider in small steps while a bass tone plays, the way a drag does. The filters must keep
// ringing through each change: starting them from silence every time makes the bass drop out.
static BOOL DragCheck(void) {
    LDACEqualizer equalizer;
    LDACEqualizerCurve curve = Curve("preamp=0 q=4.3 25=9 8000=0.1");
    LDACEqualizerInit(&equalizer, 48000, &curve);
    float pcm[256];
    double lowest = INFINITY, peak = 0;
    for (int block = 0; block < 1500; block++) {
        if (block >= 750 && block % 20 == 0) {
            curve.db[1] += 0.1;
            LDACEqualizerSetCurve(&equalizer, &curve, 2400);
        }
        for (int index = 0; index < 128; index++)
            pcm[index * 2] = pcm[index * 2 + 1] = (float)(0.2 * sin(2 * M_PI * 25 * (block * 128 + index) / 48000.0));
        LDACEqualizerProcess(&equalizer, pcm, 128);
        for (int index = 0; index < 128; index++) peak = fmax(peak, fabs(pcm[index * 2]));
        if (block % 15 == 14) {  // One 25 Hz period.
            if (block >= 735) lowest = fmin(lowest, peak);
            peak = 0;
        }
    }
    return Check(20 * log10(lowest / 0.2) > 8.5, "dragging-a-slider-keeps-the-bass");
}

static BOOL FadeChecks(void) {
    BOOL passed = DragCheck();
    passed &= Check(SwitchStepRatio(0, NO) > 1.5, "instant-switch-fixture-detects-a-jump");
    passed &= Check(SwitchStepRatio(2400, NO) < 1.1, "curve-change-fades-without-a-jump");
    passed &= Check(SwitchStepRatio(2400, YES) < 1.1, "curve-change-during-fade-has-no-jump");
    LDACEqualizer equalizer;
    LDACEqualizerCurve off = Curve("off"), bright = Curve(Bright);
    LDACEqualizerInit(&equalizer, 48000, &off);
    LDACEqualizerSetCurve(&equalizer, &bright, 2400);
    double preGain = LDACEqualizerPreGainDB(&equalizer);
    passed &= Check(fabs(ToneGainDB(&equalizer, 1000, 48000) - (5 + preGain)) < 0.5, "fade-ends-on-new-curve");
    return passed;
}

int main(void) {
    setbuf(stdout, NULL);
    BOOL passed = ParseChecks();
    passed &= PassThroughChecks();
    passed &= ResponseChecks();
    passed &= GraphicChecks();
    passed &= StabilityChecks();
    passed &= SpacingChecks();
    passed &= PreampChecks();
    passed &= DescribeChecks();
    passed &= HeadroomChecks();
    passed &= LimiterChecks();
    passed &= ChannelAndSignalChecks();
    passed &= RateChecks();
    passed &= FadeChecks();
    printf("EQUALIZER_TESTS result=%s\n", passed ? "PASS" : "FAIL");
    return passed ? 0 : 1;
}
