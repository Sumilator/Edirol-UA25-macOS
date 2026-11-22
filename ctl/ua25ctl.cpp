// ua25ctl — "Driver Settings" for the UA25-Native CoreAudio driver.
// Command-line equivalent of Roland's UA-25 preference pane. Talks to the HAL
// plug-in through its custom device property 'u25s' (CFDictionary).
//
//   ua25ctl                         show settings and status
//   ua25ctl buffer <0-8 | Nms>     Audio Buffer Size: step, or 1ms 1.5ms 2ms 3ms 4ms 5.5ms 7ms 10ms 15ms (default 4ms)
//   ua25ctl margin <0-64>           Recording Margin (default 2)
//   ua25ctl timing <-999..999>      Recording Timing in samples (default 0)
//   ua25ctl thru <left|right|both> <on|off>   hardware input pass-through
//   ua25ctl lowlatency <on|off>     experimental late-fill playback
//   ua25ctl defaults                restore defaults
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <strings.h>
#include "ua25_core.h"

static const AudioObjectPropertySelector kPropSettings = 'u25s';

static AudioObjectID FindDevice() {
    CFStringRef uid = CFSTR("UA25-Native");
    AudioObjectID dev = kAudioObjectUnknown;
    AudioValueTranslation t = { &uid, sizeof uid, &dev, sizeof dev };
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDeviceForUID, kAudioObjectPropertyScopeGlobal, 0 };
    UInt32 sz = sizeof t;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, nullptr, &sz, &t) != noErr) return kAudioObjectUnknown;
    return dev;
}
static CFDictionaryRef GetSettings(AudioObjectID dev) {
    AudioObjectPropertyAddress a = { kPropSettings, kAudioObjectPropertyScopeGlobal, 0 };
    CFPropertyListRef p = nullptr; UInt32 sz = sizeof p;
    if (AudioObjectGetPropertyData(dev, &a, 0, nullptr, &sz, &p) != noErr || !p) return nullptr;
    if (CFGetTypeID(p) != CFDictionaryGetTypeID()) { CFRelease(p); return nullptr; }
    return (CFDictionaryRef)p;
}
static int Int(CFDictionaryRef d, const char* k, int def = 0) {
    CFStringRef key = CFStringCreateWithCString(nullptr, k, kCFStringEncodingUTF8);
    CFTypeRef v = CFDictionaryGetValue(d, key); CFRelease(key);
    int out = def;
    if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &out);
    else if (v && CFGetTypeID(v) == CFBooleanGetTypeID()) out = CFBooleanGetValue((CFBooleanRef)v);
    return out;
}
static bool Set(AudioObjectID dev, CFDictionaryRef changes) {
    AudioObjectPropertyAddress a = { kPropSettings, kAudioObjectPropertyScopeGlobal, 0 };
    CFPropertyListRef p = changes;
    OSStatus s = AudioObjectSetPropertyData(dev, &a, 0, nullptr, sizeof p, &p);
    if (s != noErr) fprintf(stderr, "set failed: %d\n", (int)s);
    return s == noErr;
}
static void Show(AudioObjectID dev) {
    CFDictionaryRef d = GetSettings(dev);
    if (!d) { fprintf(stderr, "could not read settings\n"); return; }
    int rate = Int(d, "SampleRate");
    int bi = Int(d, "BufferIndex");
    printf("UA-25 Driver Settings (UA25-Native)\n");
    printf("  Device               : %s, %d Hz, %s\n", Int(d, "Present") ? "connected" : "not connected", rate, Int(d, "Running") ? "running" : "idle");
    printf("  Audio Buffer Size    : %g ms (step %d of 0-8)\n", ua25::kBufferStepMs[bi < 0 ? 0 : bi > 8 ? 8 : bi], bi);
    printf("  Recording Margin     : %d\n", Int(d, "RecMargin"));
    printf("  Recording Timing     : %d samples\n", Int(d, "RecTiming"));
    printf("  Pass-through L / R   : %s / %s\n", Int(d, "PassThruLeft") ? "on" : "off", Int(d, "PassThruRight") ? "on" : "off");
    printf("  Low latency mode     : %s (experimental)\n", Int(d, "LowLatency") ? "on" : "off");
    printf("  Reported to CoreAudio: safety offset out %d / in %d, latency out %d / in %d frames\n",
           Int(d, "OutputSafetyOffset"), Int(d, "InputSafetyOffset"), Int(d, "OutputLatency"), Int(d, "InputLatency"));
    if (Int(d, "Running"))
        printf("  Stream counters      : in-errors %d, out-errors %d, resyncs %d, feedback underruns %d, clock jumps %d\n",
               Int(d, "InErrors"), Int(d, "OutErrors"), Int(d, "Resyncs"), Int(d, "FeedbackUnderruns"), Int(d, "ClockDiscontinuities"));
    if (Int(d, "Running")) {
        printf("  Playback feeder      : real-time %s, late wake-ups %d, skipped %d frames, worst slack %d ms, pool exhausted %d\n",
               Int(d, "RTThread") ? "YES" : "NO", Int(d, "RTLateWakeups"), Int(d, "SkippedFrames"), Int(d, "MinOutSlackMs"), Int(d, "PoolExhausted"));
        printf("  USB enqueue          : worst %d us (feeder pass %d us), >1 ms %d, >5 ms %d; completions late up to in %d / out %d ms\n",
               Int(d, "MaxEnqueueUs"), Int(d, "MaxFeederUs"), Int(d, "EnqueueOver1ms"), Int(d, "EnqueueOver5ms"), Int(d, "MaxInLateMs"), Int(d, "MaxOutLateMs"));
    }
    if (Int(d, "Running") && Int(d, "LowLatencyActive"))
        printf("  Late fill            : misses %d, closest fill %d ms before the bus\n", Int(d, "FillMisses"), Int(d, "MinFillSlackMs"));
    if (Int(d, "Running"))
        printf("  Late ring accesses   : output %d (worst %d frames), input %d (worst %d frames)   <- clicks if non-zero\n",
               Int(d, "OutputLateReads"), Int(d, "OutputLateMaxFrames"), Int(d, "InputLateReads"), Int(d, "InputLateMaxFrames"));
    CFRelease(d);
}
static CFMutableDictionaryRef NewDict() { return CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks); }
static void PutInt(CFMutableDictionaryRef d, CFStringRef k, int v) { CFNumberRef n = CFNumberCreate(nullptr, kCFNumberIntType, &v); CFDictionarySetValue(d, k, n); CFRelease(n); }

static void Usage() {
    fprintf(stderr, "usage: ua25ctl [buffer <0-8|Nms> | margin <0-64> | timing <-999..999> | thru <left|right|both> <on|off> | lowlatency <on|off> | defaults]\n");
}

int main(int argc, char** argv) {
    AudioObjectID dev = FindDevice();
    if (dev == kAudioObjectUnknown) {
        fprintf(stderr, "UA-25 not found. Is UA25-Native installed, the UA-25 connected and its ADVANCE switch on?\n");
        return 1;
    }
    if (argc < 2) { Show(dev); return 0; }
    CFMutableDictionaryRef c = NewDict();
    const char* cmd = argv[1];
    if (!strcmp(cmd, "buffer") && argc > 2) {
        const char* v = argv[2];
        size_t L = strlen(v);
        int idx = -1;
        if (L > 2 && !strcasecmp(v + L - 2, "ms")) {                 // e.g. "5.5ms"
            double ms = atof(v);
            for (int i = 0; i < ua25::kNumBufferSteps; ++i) if (std::fabs(ua25::kBufferStepMs[i] - ms) < 0.01) idx = i;
        } else if (L == 1 && v[0] >= '0' && v[0] <= '8') {
            idx = v[0] - '0';
        }
        if (idx < 0) { fprintf(stderr, "buffer: give a step 0-8, or a size with ms: 1ms 1.5ms 2ms 3ms 4ms 5.5ms 7ms 10ms 15ms\n"); return 2; }
        PutInt(c, CFSTR("BufferIndex"), idx);
    } else if (!strcmp(cmd, "margin") && argc > 2) {
        PutInt(c, CFSTR("RecMargin"), atoi(argv[2]));
    } else if (!strcmp(cmd, "timing") && argc > 2) {
        PutInt(c, CFSTR("RecTiming"), atoi(argv[2]));
    } else if (!strcmp(cmd, "thru") && argc > 3) {
        bool on = !strcasecmp(argv[3], "on") || !strcmp(argv[3], "1");
        bool l = strcasecmp(argv[2], "right") != 0, r = strcasecmp(argv[2], "left") != 0;
        if (l) CFDictionarySetValue(c, CFSTR("PassThruLeft"), on ? kCFBooleanTrue : kCFBooleanFalse);
        if (r) CFDictionarySetValue(c, CFSTR("PassThruRight"), on ? kCFBooleanTrue : kCFBooleanFalse);
    } else if (!strcmp(cmd, "lowlatency") && argc > 2) {
        bool on = !strcasecmp(argv[2], "on") || !strcmp(argv[2], "1");
        CFDictionarySetValue(c, CFSTR("LowLatency"), on ? kCFBooleanTrue : kCFBooleanFalse);
    } else if (!strcmp(cmd, "defaults")) {
        PutInt(c, CFSTR("BufferIndex"), ua25::kDefaultBufferIndex);
        PutInt(c, CFSTR("RecMargin"), ua25::kDefaultRecMargin);
        PutInt(c, CFSTR("RecTiming"), ua25::kDefaultRecTiming);
        CFDictionarySetValue(c, CFSTR("LowLatency"), kCFBooleanFalse);
    } else { Usage(); CFRelease(c); return 2; }
    bool ok = Set(dev, c);
    CFRelease(c);
    if (ok) Show(dev);
    return ok ? 0 : 1;
}
