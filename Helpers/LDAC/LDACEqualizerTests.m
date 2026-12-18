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
                             "1=1 2=1 3=1 4=1 5=1 6=1 7=1 8=1 9=1 10=1 11=1 12=1 13=1"};
    BOOL rejected = YES;
    for (size_t index = 0; index < sizeof(invalid) / sizeof(*invalid); index++) {
        if (LDACEqualizerParse(invalid[index], &curve)) {
            printf("EQUALIZER_CHECK name=parse-rejects detail=accepted text=\"%s\"\n", invalid[index]);
            rejected = NO;
        }
    }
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

static double PeakResponseDB(const LDACEqualizer *equalizer) {
    double peak = -INFINITY;
    for (double hz = 20; hz <= 20000; hz *= 1.005) peak = fmax(peak, LDACEqualizerResponseDB(equalizer, hz));
    return peak;
}

static BOOL HeadroomChecks(void) {
    LDACEqualizer equalizer;
    LDACEqualizerCurve bright = Curve(Bright), relaxed = Curve(Relaxed);
    LDACEqualizerInit(&equalizer, 48000, &bright);
    double peak = PeakResponseDB(&equalizer);
    BOOL passed = Check(peak <= 0.01 && peak > -0.25 && LDACEqualizerPreGainDB(&equalizer) < -8.5,
                        "boost-leaves-no-gain-above-unity");
    LDACEqualizerInit(&equalizer, 48000, &relaxed);
    passed &= Check(LDACEqualizerPreGainDB(&equalizer) == 0 && PeakResponseDB(&equalizer) <= 0.01
                    && fabs(LDACEqualizerResponseDB(&equalizer, 16000) + 8) < 0.5, "cut-adds-no-attenuation");
    return passed;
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

static BOOL FadeChecks(void) {
    BOOL passed = Check(SwitchStepRatio(0, NO) > 1.5, "instant-switch-fixture-detects-a-jump");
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
    passed &= HeadroomChecks();
    passed &= ChannelAndSignalChecks();
    passed &= RateChecks();
    passed &= FadeChecks();
    printf("EQUALIZER_TESTS result=%s\n", passed ? "PASS" : "FAIL");
    return passed ? 0 : 1;
}
