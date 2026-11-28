// UA25HAL.mm — CoreAudio AudioServerPlugIn for the Roland/EDIROL UA-25 (ADVANCE mode).
//
// User-space replacement for Roland's RDUSB0074Dev.kext: runs inside coreaudiod,
// streams over IOUSBHost isochronous pipes (common/UA25USB.mm) and publishes one
// 2-in / 2-out device named like Roland's ("UA-25 44.1kHz").
//
// Objects:  1 plug-in · 2 device · 3 input stream · 4 output stream
//           5 output volume (software, as Roland) · 6 output mute (software)
// Custom device property 'u25s' (CFDictionary): Roland's "Driver Settings"
//   BufferIndex 0..8 (1,1.5,2,3,4,5.5,7,10,15 ms) · RecMargin 0..64 · RecTiming -999..999
//   PassThruLeft / PassThruRight (bool, hardware input monitoring via vendor request)
//   + read-only status keys (SampleRate, Running, counters).
#import <Foundation/Foundation.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <mach/mach_time.h>
#include <atomic>
#include <cmath>
#include <mutex>
#include <os/log.h>
#include <sys/mman.h>
#include <errno.h>
#include "UA25USB.h"

using namespace ua25;

// ---------------------------------------------------------------------------
// constants & state
// ---------------------------------------------------------------------------
enum : AudioObjectID { kObjPlugIn = kAudioObjectPlugInObject, kObjDevice = 2, kObjStreamIn = 3, kObjStreamOut = 4, kObjVolume = 5, kObjMute = 6 };
static const AudioObjectPropertySelector kPropSettings = 'u25s';
static const AudioObjectPropertyElement kElemMain = 0;
static const UInt32 kRingFrames = 16384;            // == zero time stamp period
static const double kTimelineOffset = kRingFrames;  // keeps HAL sample times positive
static const double kVolMinDB = -64.0;
static CFStringRef const kDeviceUID = CFSTR("UA25-Native");
static CFStringRef const kModelUID = CFSTR("EDIROL-UA25-Advanced");

static os_log_t Log() { static os_log_t l = os_log_create("com.sumilator.ua25", "hal"); return l; }

struct Settings {
    int bufferIndex = kDefaultBufferIndex, recMargin = kDefaultRecMargin, recTiming = kDefaultRecTiming;
    bool thruL = false, thruR = false;
    bool lowLatency = false;   // experimental late-fill playback
};
struct Timing { UInt32 outSafety = 0, inSafety = 0, outLatency = 0, inLatency = 0, outK = 1, outLead = 6, inK = 4, inN = 8,
                 lateFill = 0, queueAhead = 40, fillLead = 3; };

struct State {
    AudioServerPlugInHostRef host = nullptr;
    std::recursive_mutex mtx;                 // guards everything except the realtime ring/clock paths
    std::atomic<UInt32> refCount{1};

    // device
    std::atomic<bool> present{false};
    DeviceSummary dev;
    ConfigInfo cfg;
    UInt32 rate = 44100;
    Settings settings;                        // what the user asked for (persisted)
    Settings ioSettings;                      // what latency/safety offsets are reported from;
                                              // updated only inside PerformDeviceConfigurationChange
    Timing timing;                            // latched at StartIO

    // IO
    Engine engine;
    UInt32 ioClients = 0;
    ClockEstimator clock;
    std::atomic<bool> gotFirstClock{false};
    float inRing[kRingFrames * 2];
    float outRing[kRingFrames * 2];
    std::atomic<float> volScalar{1.0f};
    std::atomic<bool> mute{false};

    // Ring timing checks (timeline sample units). Late = one side touched the ring
    // before the other side had filled it -> audible click / dropout.
    std::atomic<double> hiWritten{0};      // end of the latest HAL WriteMix
    std::atomic<double> hiCaptured{0};     // end of the latest captured USB data
    std::atomic<bool> halWrote{false};
    std::atomic<uint64_t> outLate{0}, inLate{0};
    std::atomic<int> outLateMax{0}, inLateMax{0};

    // hot-plug
    dispatch_queue_t q = nil;
    IONotificationPortRef port = nullptr;
    io_iterator_t addIt = 0, remIt = 0;
};
static State* G = nullptr;

static Timing ComputeTiming(UInt32 rate, const Settings& s) {
    Timing t;
    double msF = rate / 1000.0;
    int idx = std::min(std::max(s.bufferIndex, 0), kNumBufferSteps - 1);
    // Playback: 2 ms transfers fed by the RT thread, kept 4 + step ms ahead of the bus
    // (step 1 ms -> 5 ms lead, default 4 ms -> 8, 15 ms -> 19). Measured on an M1 (v0.1.8):
    // 8 ms lead gives zero errors with >= 6 ms worst-case slack. We read the ring when a frame
    // enters the lead window, so the HAL must have written it by then (+1 ms feeder period).
    t.outK = 2; t.outLead = 4 + (UInt32)std::ceil(kBufferStepMs[idx]);
    // Margin between the HAL's write deadline and the moment we read the ring: covers late HAL
    // IO cycles (heavy DAW sessions render late) and clock-estimate phase error. Like Roland's
    // "Audio Buffer Size" (which set IOAudio's sample offset), it follows the buffer step, with
    // a 4 ms floor. (v0.1.10: +1 ms clicked; v0.1.18: fixed +4 ms glitched under heavy load.)
    double margin = std::max(4.0, kBufferStepMs[idx]);
    t.outSafety  = (UInt32)std::ceil((t.outLead + t.outK + margin) * msF);
    if (s.lowLatency) {
        // Late fill: transfers are queued 40 ms ahead and filled 3 ms (+ buffer step) before
        // the bus, so the HAL must have written a frame by then (+4 ms margin as above).
        t.lateFill = 1;
        t.queueAhead = 100;                                         // deep queue: rides out ~100 ms system stalls
        t.fillLead = 2 + (UInt32)std::ceil(kBufferStepMs[idx] / 2.0);   // step 6 (7 ms) -> 6 ms
        t.outSafety = (UInt32)std::ceil((t.fillLead + t.outK + margin) * msF);
    }
    // Capture: 4 ms transfers. Data reaches us one transfer later plus completion delivery
    // delay, measured up to ~12 ms on an M1. Recording Margin (Roland's term) adds to that.
    t.inK = 4; t.inN = 24;   // 96 ms of capture queued: depth costs no latency, survives long stalls
    t.inSafety   = (UInt32)std::ceil((t.inK + 12 + std::max(0, s.recMargin)) * msF);
    t.outLatency = RolandOutputHwLatency(rate);
    t.inLatency  = (UInt32)std::max(0, RolandInputHwLatency(rate) - s.recTiming);
    return t;
}

static float VolumeGain() {
    if (G->mute) return 0.f;
    float s = G->volScalar;
    return s * s;                                // scalar^2 taper: dB = 40·log10(scalar)
}
static Float32 ScalarToDB(Float32 s) { return s <= 0.f ? (Float32)kVolMinDB : std::max((Float32)kVolMinDB, 40.f * std::log10(s)); }
static Float32 DBToScalar(Float32 db) { if (db <= kVolMinDB) return 0.f; if (db >= 0) return 1.f; return std::pow(10.f, db / 40.f); }

// ---------------------------------------------------------------------------
// notifications & persistence
// ---------------------------------------------------------------------------
static void Changed(AudioObjectID obj, std::initializer_list<AudioObjectPropertyAddress> addrs) {
    if (!G->host) return;
    std::vector<AudioObjectPropertyAddress> v(addrs);
    G->host->PropertiesChanged(G->host, obj, (UInt32)v.size(), v.data());
}
static AudioObjectPropertyAddress A(AudioObjectPropertySelector s, AudioObjectPropertyScope sc = kAudioObjectPropertyScopeGlobal) { return {s, sc, kElemMain}; }

static CFNumberRef Num(int v) { return CFNumberCreate(nullptr, kCFNumberIntType, &v); }
static int GetInt(CFDictionaryRef d, CFStringRef k, int def) {
    CFTypeRef v = CFDictionaryGetValue(d, k);
    int out = def;
    if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &out);
    else if (v && CFGetTypeID(v) == CFBooleanGetTypeID()) out = CFBooleanGetValue((CFBooleanRef)v) ? 1 : 0;
    return out;
}
static CFDictionaryRef SettingsDict(bool withStatus) {
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    auto put = [&](CFStringRef k, int v) { CFNumberRef n = Num(v); CFDictionarySetValue(d, k, n); CFRelease(n); };
    const Settings& s = G->settings;
    put(CFSTR("BufferIndex"), s.bufferIndex);
    put(CFSTR("RecMargin"), s.recMargin);
    put(CFSTR("RecTiming"), s.recTiming);
    CFDictionarySetValue(d, CFSTR("PassThruLeft"), s.thruL ? kCFBooleanTrue : kCFBooleanFalse);
    CFDictionarySetValue(d, CFSTR("PassThruRight"), s.thruR ? kCFBooleanTrue : kCFBooleanFalse);
    CFDictionarySetValue(d, CFSTR("LowLatency"), s.lowLatency ? kCFBooleanTrue : kCFBooleanFalse);
    if (withStatus) {
        put(CFSTR("SampleRate"), (int)G->rate);
        put(CFSTR("Present"), G->present ? 1 : 0);
        put(CFSTR("Running"), G->ioClients > 0 ? 1 : 0);
        Timing t = ComputeTiming(G->rate, G->ioSettings);
        put(CFSTR("OutputSafetyOffset"), (int)t.outSafety); put(CFSTR("InputSafetyOffset"), (int)t.inSafety);
        put(CFSTR("OutputLatency"), (int)t.outLatency); put(CFSTR("InputLatency"), (int)t.inLatency);
        if (G->engine.IsRunning()) {
            auto st = G->engine.GetStats();
            put(CFSTR("InErrors"), (int)st.inErrors); put(CFSTR("OutErrors"), (int)st.outErrors);
            put(CFSTR("Resyncs"), (int)st.resyncs); put(CFSTR("FeedbackUnderruns"), (int)st.fbUnderruns);
            put(CFSTR("SkippedFrames"), (int)st.skippedFrames);
            put(CFSTR("RTThread"), st.rtThread ? 1 : 0); put(CFSTR("RTLateWakeups"), (int)st.rtLateWakeups);
            put(CFSTR("MaxEnqueueUs"), (int)st.maxEnqueueUs); put(CFSTR("MaxFeederUs"), (int)st.maxTopUpUs);
            put(CFSTR("EnqueueOver1ms"), (int)st.enqueueOver1ms); put(CFSTR("EnqueueOver5ms"), (int)st.enqueueOver5ms);
            put(CFSTR("MinOutSlackMs"), st.minOutSlack == INT64_MAX ? -1 : (int)st.minOutSlack);
            put(CFSTR("MaxInLateMs"), (int)st.maxInLateMs); put(CFSTR("MaxOutLateMs"), (int)st.maxOutLateMs);
            put(CFSTR("PoolExhausted"), (int)st.poolExhausted);
            put(CFSTR("FillMisses"), (int)st.fillMisses);
            put(CFSTR("MinFillSlackMs"), st.minFillSlackFrames == INT64_MAX ? -1 : (int)st.minFillSlackFrames);
            put(CFSTR("LowLatencyActive"), G->timing.lateFill ? 1 : 0);
            put(CFSTR("ClockDiscontinuities"), (int)G->clock.discontinuities());
            put(CFSTR("OutputLateReads"), (int)G->outLate.load()); put(CFSTR("OutputLateMaxFrames"), G->outLateMax.load());
            put(CFSTR("InputLateReads"), (int)G->inLate.load());   put(CFSTR("InputLateMaxFrames"), G->inLateMax.load());
        }
    }
    return d;
}
static void SaveSettings() {
    if (!G->host) return;
    CFDictionaryRef d = SettingsDict(false);
    G->host->WriteToStorage(G->host, CFSTR("settings"), d);
    CFRelease(d);
    Float32 v = G->volScalar; CFNumberRef vn = CFNumberCreate(nullptr, kCFNumberFloat32Type, &v);
    G->host->WriteToStorage(G->host, CFSTR("volume"), vn); CFRelease(vn);
    G->host->WriteToStorage(G->host, CFSTR("mute"), G->mute ? kCFBooleanTrue : kCFBooleanFalse);
}
static void ApplySettingsDict(CFDictionaryRef d, bool sendThru) {
    Settings& s = G->settings;
    bool oldL = s.thruL, oldR = s.thruR;
    s.bufferIndex = std::min(std::max(GetInt(d, CFSTR("BufferIndex"), s.bufferIndex), 0), kNumBufferSteps - 1);
    s.recMargin   = std::min(std::max(GetInt(d, CFSTR("RecMargin"), s.recMargin), kRecMarginMin), kRecMarginMax);
    s.recTiming   = std::min(std::max(GetInt(d, CFSTR("RecTiming"), s.recTiming), kRecTimingMin), kRecTimingMax);
    s.thruL = GetInt(d, CFSTR("PassThruLeft"), s.thruL) != 0;
    s.thruR = GetInt(d, CFSTR("PassThruRight"), s.thruR) != 0;
    s.lowLatency = GetInt(d, CFSTR("LowLatency"), s.lowLatency) != 0;
    if (sendThru && G->present) {
        std::string err;
        for (int sel = 1; sel <= 2; ++sel) {
            bool on = sel == 1 ? s.thruL : s.thruR, was = sel == 1 ? oldL : oldR;
            if (on == was) continue;
            bool ok = G->engine.IsRunning() ? G->engine.SendVendorRequest(kReqPassThru, PassThruValue(sel, on), 0, &err)
                                            : SendPassThru(G->dev, sel, on, &err);
            if (!ok) os_log_error(Log(), "pass-through request failed: %{public}s", err.c_str());
        }
    }
}
static void LoadSettings() {
    if (!G->host) return;
    CFPropertyListRef p = nullptr;
    if (G->host->CopyFromStorage(G->host, CFSTR("settings"), &p) == 0 && p) {
        if (CFGetTypeID(p) == CFDictionaryGetTypeID()) ApplySettingsDict((CFDictionaryRef)p, false);
        CFRelease(p);
    }
    p = nullptr;
    if (G->host->CopyFromStorage(G->host, CFSTR("volume"), &p) == 0 && p) {
        Float32 v = 1; if (CFGetTypeID(p) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)p, kCFNumberFloat32Type, &v);
        G->volScalar = std::min(1.f, std::max(0.f, v)); CFRelease(p);
    }
    p = nullptr;
    if (G->host->CopyFromStorage(G->host, CFSTR("mute"), &p) == 0 && p) {
        if (CFGetTypeID(p) == CFBooleanGetTypeID()) G->mute = CFBooleanGetValue((CFBooleanRef)p);
        CFRelease(p);
    }
}

// ---------------------------------------------------------------------------
// hot-plug
// ---------------------------------------------------------------------------
static void PublishDeviceList() {
    Changed(kObjPlugIn, {A(kAudioPlugInPropertyDeviceList), A(kAudioObjectPropertyOwnedObjects)});
}
static void DeviceArrived(void*, io_iterator_t it) {
    io_service_t s; while ((s = IOIteratorNext(it))) IOObjectRelease(s);
    std::lock_guard<std::recursive_mutex> g(G->mtx);
    if (G->present) return;
    DeviceSummary d; ConfigInfo c; std::string err; bool did = false;
    if (!FindDevice(d)) return;
    if (!EnsureConfigured(d, &c, nullptr, &did, &err)) {
        os_log_error(Log(), "UA-25 found but not usable: %{public}s", err.c_str());
        IOObjectRelease(d.service);
        return;
    }
    if (G->dev.service) IOObjectRelease(G->dev.service);
    G->dev = d; G->cfg = c; G->rate = c.rate();
    G->present = true;
    os_log(Log(), "UA-25 attached: %u Hz, playback %d, capture %d, midi %d%{public}s", G->rate,
           c.out.present, c.in.present, c.midi.present, did ? " (configured)" : "");
    // restore hardware pass-through state
    for (int sel = 1; sel <= 2; ++sel) {
        bool on = sel == 1 ? G->settings.thruL : G->settings.thruR;
        if (on) { std::string e2; if (!SendPassThru(G->dev, sel, true, &e2)) os_log_error(Log(), "pass-through restore: %{public}s", e2.c_str()); }
    }
    PublishDeviceList();
}
static void DeviceRemoved(void*, io_iterator_t it) {
    bool ours = false;
    io_service_t s;
    while ((s = IOIteratorNext(it))) {
        uint64_t id = 0; IORegistryEntryGetRegistryEntryID(s, &id);
        if (id == G->dev.registryID) ours = true;
        IOObjectRelease(s);
    }
    if (!ours) return;
    std::lock_guard<std::recursive_mutex> g(G->mtx);
    os_log(Log(), "UA-25 detached");
    G->engine.Stop();
    G->present = false;
    Changed(kObjDevice, {A(kAudioDevicePropertyDeviceIsAlive), A(kAudioDevicePropertyDeviceIsRunning)});
    PublishDeviceList();
}
static void StartHotplug() {
    G->q = dispatch_queue_create("com.sumilator.ua25.hotplug", DISPATCH_QUEUE_SERIAL);
    G->port = IONotificationPortCreate(MACH_PORT_NULL);
    IONotificationPortSetDispatchQueue(G->port, G->q);
    auto match = [] {
        CFMutableDictionaryRef m = IOServiceMatching("IOUSBHostDevice");
        UInt32 vid = kVendorID, pid = kProductAdvanced;
        CFNumberRef v = CFNumberCreate(nullptr, kCFNumberSInt32Type, &vid), p = CFNumberCreate(nullptr, kCFNumberSInt32Type, &pid);
        CFDictionarySetValue(m, CFSTR("idVendor"), v); CFDictionarySetValue(m, CFSTR("idProduct"), p);
        CFRelease(v); CFRelease(p);
        return m;
    };
    IOServiceAddMatchingNotification(G->port, kIOFirstMatchNotification, match(), DeviceArrived, nullptr, &G->addIt);
    IOServiceAddMatchingNotification(G->port, kIOTerminatedNotification, match(), DeviceRemoved, nullptr, &G->remIt);
    dispatch_async(G->q, ^{ DeviceArrived(nullptr, G->addIt); DeviceRemoved(nullptr, G->remIt); });  // arm + handle already-present
}

// ---------------------------------------------------------------------------
// property helpers
// ---------------------------------------------------------------------------
template <class T> static OSStatus Put(const T& v, UInt32 inSize, UInt32* outSize, void* out) {
    *outSize = sizeof(T);
    if (!out) return 0;
    if (inSize < sizeof(T)) return kAudioHardwareBadPropertySizeError;
    memcpy(out, &v, sizeof(T));
    return 0;
}
static OSStatus PutCF(CFTypeRef v, UInt32 inSize, UInt32* outSize, void* out) {   // caller releases
    *outSize = sizeof(CFTypeRef);
    if (!out) return 0;
    if (inSize < sizeof(CFTypeRef)) return kAudioHardwareBadPropertySizeError;
    CFRetain(v);
    memcpy(out, &v, sizeof v);
    return 0;
}
template <class T> static OSStatus PutArray(const T* v, UInt32 n, UInt32 inSize, UInt32* outSize, void* out) {
    if (!out) { *outSize = n * (UInt32)sizeof(T); return 0; }
    UInt32 c = std::min(n, inSize / (UInt32)sizeof(T));
    memcpy(out, v, c * sizeof(T));
    *outSize = c * (UInt32)sizeof(T);
    return 0;
}
static AudioStreamBasicDescription Format() {
    AudioStreamBasicDescription f = {};
    f.mSampleRate = G->rate; f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = 8; f.mFramesPerPacket = 1; f.mBytesPerFrame = 8; f.mChannelsPerFrame = 2; f.mBitsPerChannel = 32;
    return f;
}
static bool ObjExists(AudioObjectID o) {
    if (o == kObjPlugIn) return true;
    if (!G->present) return false;
    if (o == kObjDevice || o == kObjVolume || o == kObjMute) return true;
    if (o == kObjStreamIn) return G->cfg.in.present;
    if (o == kObjStreamOut) return G->cfg.out.present;
    return false;
}
static CFStringRef DeviceName() {
    char r[16];
    if (G->rate % 1000) snprintf(r, sizeof r, "%.1fkHz", G->rate / 1000.0); else snprintf(r, sizeof r, "%ukHz", G->rate / 1000);
    std::string n = std::string("UA-25 ") + r;
    if (G->cfg.out.present != G->cfg.in.present) n += G->cfg.out.present ? " PLAY" : " REC";   // Roland naming
    return CFStringCreateWithCString(nullptr, n.c_str(), kCFStringEncodingUTF8);
}

// Core property dispatcher. out == nullptr -> size query only.
static OSStatus Prop(AudioObjectID obj, const AudioObjectPropertyAddress* a, UInt32 qSize, const void* qData,
                     UInt32 inSize, UInt32* outSize, void* out) {
    const AudioObjectPropertySelector s = a->mSelector;
    if (!ObjExists(obj)) return kAudioHardwareBadObjectError;
    switch (obj) {
    case kObjPlugIn:
        switch (s) {
        case kAudioObjectPropertyBaseClass: return Put<AudioClassID>(kAudioObjectClassID, inSize, outSize, out);
        case kAudioObjectPropertyClass: return Put<AudioClassID>(kAudioPlugInClassID, inSize, outSize, out);
        case kAudioObjectPropertyOwner: return Put<AudioObjectID>(kAudioObjectUnknown, inSize, outSize, out);
        case kAudioObjectPropertyManufacturer: return PutCF(CFSTR("UA25-Native (Sumilator)"), inSize, outSize, out);
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: {
            AudioObjectID d = kObjDevice;
            return PutArray(&d, G->present ? 1 : 0, inSize, outSize, out);
        }
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            AudioObjectID r = kAudioObjectUnknown;
            if (qSize == sizeof(CFStringRef) && qData) { CFStringRef uid = *(const CFStringRef*)qData; if (G->present && uid && CFEqual(uid, kDeviceUID)) r = kObjDevice; }
            return Put(r, inSize, outSize, out);
        }
        case kAudioPlugInPropertyResourceBundle: return PutCF(CFSTR(""), inSize, outSize, out);
        }
        break;

    case kObjDevice:
        switch (s) {
        case kAudioObjectPropertyBaseClass: return Put<AudioClassID>(kAudioObjectClassID, inSize, outSize, out);
        case kAudioObjectPropertyClass: return Put<AudioClassID>(kAudioDeviceClassID, inSize, outSize, out);
        case kAudioObjectPropertyOwner: return Put<AudioObjectID>(kObjPlugIn, inSize, outSize, out);
        case kAudioObjectPropertyName: { CFStringRef n = DeviceName(); OSStatus r = PutCF(n, inSize, outSize, out); CFRelease(n); return r; }
        case kAudioObjectPropertyManufacturer: return PutCF(CFSTR("EDIROL"), inSize, outSize, out);
        case kAudioObjectPropertyModelName: return PutCF(CFSTR("UA-25"), inSize, outSize, out);
        case kAudioObjectPropertyOwnedObjects: {
            AudioObjectID ids[4]; UInt32 n = 0;
            bool g = a->mScope == kAudioObjectPropertyScopeGlobal;
            if (G->cfg.in.present && (g || a->mScope == kAudioObjectPropertyScopeInput)) ids[n++] = kObjStreamIn;
            if (G->cfg.out.present && (g || a->mScope == kAudioObjectPropertyScopeOutput)) { ids[n++] = kObjStreamOut; ids[n++] = kObjVolume; ids[n++] = kObjMute; }
            return PutArray(ids, n, inSize, outSize, out);
        }
        case kAudioDevicePropertyDeviceUID: return PutCF(kDeviceUID, inSize, outSize, out);
        case kAudioDevicePropertyModelUID: return PutCF(kModelUID, inSize, outSize, out);
        case kAudioDevicePropertyTransportType: return Put<UInt32>(kAudioDeviceTransportTypeUSB, inSize, outSize, out);
        case kAudioDevicePropertyRelatedDevices: { AudioObjectID d = kObjDevice; return PutArray(&d, 1, inSize, outSize, out); }
        case kAudioDevicePropertyClockDomain: return Put<UInt32>('UA25', inSize, outSize, out);
        case kAudioDevicePropertyDeviceIsAlive: return Put<UInt32>(G->present ? 1 : 0, inSize, outSize, out);
        case kAudioDevicePropertyDeviceIsRunning: return Put<UInt32>(G->ioClients > 0 ? 1 : 0, inSize, outSize, out);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: return Put<UInt32>(1, inSize, outSize, out);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: return Put<UInt32>(1, inSize, outSize, out);
        case kAudioDevicePropertyIsHidden: return Put<UInt32>(0, inSize, outSize, out);
        case kAudioDevicePropertyClockIsStable: return Put<UInt32>(1, inSize, outSize, out);
        case kAudioDevicePropertyLatency: {
            Timing t = G->ioClients ? G->timing : ComputeTiming(G->rate, G->ioSettings);
            return Put<UInt32>(a->mScope == kAudioObjectPropertyScopeInput ? t.inLatency : t.outLatency, inSize, outSize, out);
        }
        case kAudioDevicePropertySafetyOffset: {
            Timing t = G->ioClients ? G->timing : ComputeTiming(G->rate, G->ioSettings);
            return Put<UInt32>(a->mScope == kAudioObjectPropertyScopeInput ? t.inSafety : t.outSafety, inSize, outSize, out);
        }
        case kAudioDevicePropertyStreams: {
            AudioObjectID ids[2]; UInt32 n = 0;
            bool g = a->mScope == kAudioObjectPropertyScopeGlobal;
            if (G->cfg.in.present && (g || a->mScope == kAudioObjectPropertyScopeInput)) ids[n++] = kObjStreamIn;
            if (G->cfg.out.present && (g || a->mScope == kAudioObjectPropertyScopeOutput)) ids[n++] = kObjStreamOut;
            return PutArray(ids, n, inSize, outSize, out);
        }
        case kAudioObjectPropertyControlList: {
            AudioObjectID ids[2] = {kObjVolume, kObjMute};
            return PutArray(ids, G->cfg.out.present ? 2 : 0, inSize, outSize, out);
        }
        case kAudioDevicePropertyNominalSampleRate: return Put<Float64>(G->rate, inSize, outSize, out);
        case kAudioDevicePropertyAvailableNominalSampleRates: { AudioValueRange r = {(Float64)G->rate, (Float64)G->rate}; return PutArray(&r, 1, inSize, outSize, out); }
        case kAudioDevicePropertyPreferredChannelsForStereo: { UInt32 ch[2] = {1, 2}; return PutArray(ch, 2, inSize, outSize, out); }
        case kAudioDevicePropertyZeroTimeStampPeriod: return Put<UInt32>(kRingFrames, inSize, outSize, out);
        case kAudioObjectPropertyCustomPropertyInfoList: {
            AudioServerPlugInCustomPropertyInfo i = {kPropSettings, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone};
            return PutArray(&i, 1, inSize, outSize, out);
        }
        case kPropSettings: {
            *outSize = sizeof(CFPropertyListRef);
            if (!out) return 0;
            if (inSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
            CFDictionaryRef d = SettingsDict(true);                 // caller releases
            memcpy(out, &d, sizeof d);
            return 0;
        }
        }
        break;

    case kObjStreamIn:
    case kObjStreamOut: {
        bool isIn = obj == kObjStreamIn;
        switch (s) {
        case kAudioObjectPropertyBaseClass: return Put<AudioClassID>(kAudioObjectClassID, inSize, outSize, out);
        case kAudioObjectPropertyClass: return Put<AudioClassID>(kAudioStreamClassID, inSize, outSize, out);
        case kAudioObjectPropertyOwner: return Put<AudioObjectID>(kObjDevice, inSize, outSize, out);
        case kAudioObjectPropertyOwnedObjects: return PutArray<AudioObjectID>(nullptr, 0, inSize, outSize, out);
        case kAudioObjectPropertyName: return PutCF(isIn ? CFSTR("UA-25 In") : CFSTR("UA-25 Out"), inSize, outSize, out);
        case kAudioStreamPropertyIsActive: return Put<UInt32>(1, inSize, outSize, out);
        case kAudioStreamPropertyDirection: return Put<UInt32>(isIn ? 1 : 0, inSize, outSize, out);
        case kAudioStreamPropertyTerminalType: return Put<UInt32>(isIn ? kAudioStreamTerminalTypeLine : kAudioStreamTerminalTypeSpeaker, inSize, outSize, out);
        case kAudioStreamPropertyStartingChannel: return Put<UInt32>(1, inSize, outSize, out);
        case kAudioStreamPropertyLatency: return Put<UInt32>(0, inSize, outSize, out);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: return Put(Format(), inSize, outSize, out);
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            AudioStreamRangedDescription r; r.mFormat = Format(); r.mSampleRateRange = {(Float64)G->rate, (Float64)G->rate};
            return PutArray(&r, 1, inSize, outSize, out);
        }
        }
        break;
    }

    case kObjVolume:
        switch (s) {
        case kAudioObjectPropertyBaseClass: return Put<AudioClassID>(kAudioLevelControlClassID, inSize, outSize, out);
        case kAudioObjectPropertyClass: return Put<AudioClassID>(kAudioVolumeControlClassID, inSize, outSize, out);
        case kAudioObjectPropertyOwner: return Put<AudioObjectID>(kObjDevice, inSize, outSize, out);
        case kAudioObjectPropertyOwnedObjects: return PutArray<AudioObjectID>(nullptr, 0, inSize, outSize, out);
        case kAudioControlPropertyScope: return Put<AudioObjectPropertyScope>(kAudioObjectPropertyScopeOutput, inSize, outSize, out);
        case kAudioControlPropertyElement: return Put<AudioObjectPropertyElement>(kElemMain, inSize, outSize, out);
        case kAudioLevelControlPropertyScalarValue: return Put<Float32>(G->volScalar, inSize, outSize, out);
        case kAudioLevelControlPropertyDecibelValue: return Put<Float32>(ScalarToDB(G->volScalar), inSize, outSize, out);
        case kAudioLevelControlPropertyDecibelRange: { AudioValueRange r = {kVolMinDB, 0.0}; return Put(r, inSize, outSize, out); }
        case kAudioLevelControlPropertyConvertScalarToDecibels:
        case kAudioLevelControlPropertyConvertDecibelsToScalar: {
            *outSize = sizeof(Float32);
            if (!out) return 0;
            if (inSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            Float32 v; memcpy(&v, out, sizeof v);                    // in/out parameter
            v = s == kAudioLevelControlPropertyConvertScalarToDecibels ? ScalarToDB(std::min(1.f, std::max(0.f, v))) : DBToScalar(v);
            memcpy(out, &v, sizeof v);
            return 0;
        }
        }
        break;

    case kObjMute:
        switch (s) {
        case kAudioObjectPropertyBaseClass: return Put<AudioClassID>(kAudioBooleanControlClassID, inSize, outSize, out);
        case kAudioObjectPropertyClass: return Put<AudioClassID>(kAudioMuteControlClassID, inSize, outSize, out);
        case kAudioObjectPropertyOwner: return Put<AudioObjectID>(kObjDevice, inSize, outSize, out);
        case kAudioObjectPropertyOwnedObjects: return PutArray<AudioObjectID>(nullptr, 0, inSize, outSize, out);
        case kAudioControlPropertyScope: return Put<AudioObjectPropertyScope>(kAudioObjectPropertyScopeOutput, inSize, outSize, out);
        case kAudioControlPropertyElement: return Put<AudioObjectPropertyElement>(kElemMain, inSize, outSize, out);
        case kAudioBooleanControlPropertyValue: return Put<UInt32>(G->mute ? 1 : 0, inSize, outSize, out);
        }
        break;
    }
    return kAudioHardwareUnknownPropertyError;
}

// ---------------------------------------------------------------------------
// AudioServerPlugInDriverInterface
// ---------------------------------------------------------------------------
static HRESULT QueryInterface(void* drv, REFIID iid, LPVOID* out);
static ULONG AddRef(void*) { return ++G->refCount; }
static ULONG Release(void*) { UInt32 c = G->refCount; if (c > 0) c = --G->refCount; return c; }

static OSStatus Initialize(AudioServerPlugInDriverRef, AudioServerPlugInHostRef host) {
    G->host = host;
    LoadSettings();
    G->ioSettings = G->settings;
    StartHotplug();
    return 0;
}
static OSStatus CreateDevice(AudioServerPlugInDriverRef, CFDictionaryRef, const AudioServerPlugInClientInfo*, AudioObjectID*) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus DestroyDevice(AudioServerPlugInDriverRef, AudioObjectID) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo*) { return 0; }
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo*) { return 0; }
static const UInt64 kChangeTiming = 1;
static OSStatus PerformConfigChange(AudioServerPlugInDriverRef, AudioObjectID, UInt64 action, void*) {
    std::lock_guard<std::recursive_mutex> g(G->mtx);
    if (action == kChangeTiming) G->ioSettings = G->settings;   // host has stopped IO; it restarts it afterwards
    return 0;
}
static OSStatus AbortConfigChange(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void*) { return 0; }

static Boolean HasProperty(AudioServerPlugInDriverRef, AudioObjectID obj, pid_t, const AudioObjectPropertyAddress* a) {
    std::lock_guard<std::recursive_mutex> g(G->mtx);
    UInt32 sz = 0;
    if (obj == kObjDevice && a->mSelector == kPropSettings) return ObjExists(obj);
    if (obj == kObjPlugIn && a->mSelector == kAudioPlugInPropertyTranslateUIDToDevice) return true;
    return Prop(obj, a, 0, nullptr, 0, &sz, nullptr) == 0;
}
static OSStatus IsPropertySettable(AudioServerPlugInDriverRef, AudioObjectID obj, pid_t, const AudioObjectPropertyAddress* a, Boolean* out) {
    std::lock_guard<std::recursive_mutex> g(G->mtx);
    UInt32 sz = 0;
    if (!ObjExists(obj)) return kAudioHardwareBadObjectError;
    if (!(obj == kObjDevice && a->mSelector == kPropSettings) && Prop(obj, a, 0, nullptr, 0, &sz, nullptr) != 0) return kAudioHardwareUnknownPropertyError;
    *out = (obj == kObjDevice && a->mSelector == kPropSettings) ||
           (obj == kObjVolume && (a->mSelector == kAudioLevelControlPropertyScalarValue || a->mSelector == kAudioLevelControlPropertyDecibelValue)) ||
           (obj == kObjMute && a->mSelector == kAudioBooleanControlPropertyValue);
    return 0;
}
static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef, AudioObjectID obj, pid_t, const AudioObjectPropertyAddress* a, UInt32 qs, const void* qd, UInt32* out) {
    std::lock_guard<std::recursive_mutex> g(G->mtx);
    return Prop(obj, a, qs, qd, 0, out, nullptr);
}
static OSStatus GetPropertyData(AudioServerPlugInDriverRef, AudioObjectID obj, pid_t, const AudioObjectPropertyAddress* a, UInt32 qs, const void* qd, UInt32 inSize, UInt32* outSize, void* out) {
    std::lock_guard<std::recursive_mutex> g(G->mtx);
    if (!out) return kAudioHardwareIllegalOperationError;
    return Prop(obj, a, qs, qd, inSize, outSize, out);
}
static OSStatus SetPropertyData(AudioServerPlugInDriverRef, AudioObjectID obj, pid_t, const AudioObjectPropertyAddress* a, UInt32, const void*, UInt32 inSize, const void* data) {
    std::lock_guard<std::recursive_mutex> g(G->mtx);
    if (!ObjExists(obj)) return kAudioHardwareBadObjectError;
    switch (obj) {
    case kObjDevice:
        if (a->mSelector == kPropSettings) {
            if (inSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
            CFPropertyListRef p; memcpy(&p, data, sizeof p);
            if (!p || CFGetTypeID(p) != CFDictionaryGetTypeID()) return kAudioHardwareIllegalOperationError;
            ApplySettingsDict((CFDictionaryRef)p, true);
            SaveSettings();
            Changed(kObjDevice, {A(kPropSettings)});
            Timing want = ComputeTiming(G->rate, G->settings), have = ComputeTiming(G->rate, G->ioSettings);
            if (memcmp(&want, &have, sizeof want) != 0 && G->host)
                // Latency/safety offsets affect IO: the host stops IO, calls PerformDeviceConfigurationChange,
                // then restarts it. (Roland's driver needed all apps restarted instead.)
                G->host->RequestDeviceConfigurationChange(G->host, kObjDevice, kChangeTiming, nullptr);
            return 0;
        }
        if (a->mSelector == kAudioDevicePropertyNominalSampleRate) {
            if (inSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
            Float64 r; memcpy(&r, data, sizeof r);
            return (UInt32)r == G->rate ? 0 : kAudioDeviceUnsupportedFormatError;   // set by the hardware switch
        }
        break;
    case kObjStreamIn: case kObjStreamOut:
        if (a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat) {
            if (inSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
            AudioStreamBasicDescription f; memcpy(&f, data, sizeof f);
            AudioStreamBasicDescription m = Format();
            return (f.mSampleRate == m.mSampleRate && f.mChannelsPerFrame == 2 && f.mFormatID == kAudioFormatLinearPCM) ? 0 : kAudioDeviceUnsupportedFormatError;
        }
        break;
    case kObjVolume:
        if (a->mSelector == kAudioLevelControlPropertyScalarValue || a->mSelector == kAudioLevelControlPropertyDecibelValue) {
            if (inSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            Float32 v; memcpy(&v, data, sizeof v);
            float s = a->mSelector == kAudioLevelControlPropertyScalarValue ? std::min(1.f, std::max(0.f, v)) : DBToScalar(v);
            if (s != G->volScalar) {
                G->volScalar = s; SaveSettings();
                Changed(kObjVolume, {A(kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal), A(kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal)});
            }
            return 0;
        }
        break;
    case kObjMute:
        if (a->mSelector == kAudioBooleanControlPropertyValue) {
            if (inSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            UInt32 v; memcpy(&v, data, sizeof v);
            if ((v != 0) != G->mute) { G->mute = v != 0; SaveSettings(); Changed(kObjMute, {A(kAudioBooleanControlPropertyValue)}); }
            return 0;
        }
        break;
    }
    return kAudioHardwareUnknownPropertyError;
}

// --- IO -------------------------------------------------------------------
static OSStatus StartIO(AudioServerPlugInDriverRef, AudioObjectID obj, UInt32) {
    std::lock_guard<std::recursive_mutex> g(G->mtx);
    if (obj != kObjDevice || !G->present) return kAudioHardwareBadObjectError;
    if (G->ioClients++ > 0) return 0;
    G->timing = ComputeTiming(G->rate, G->ioSettings);
    memset(G->inRing, 0, sizeof G->inRing);
    memset(G->outRing, 0, sizeof G->outRing);
    double tps = HostTicksPerSecond() / G->rate;
    G->clock.rateHint = G->rate;
    G->clock.reset(kTimelineOffset, (double)HostNow(), tps);
    G->gotFirstClock = false;
    G->hiWritten = 0; G->hiCaptured = 0; G->halWrote = false;
    G->outLate = 0; G->inLate = 0; G->outLateMax = 0; G->inLateMax = 0;

    Engine::Options opt;
    opt.outFramesPerXfer = G->timing.outK; opt.outLeadMs = G->timing.outLead;
    opt.lateFill = G->timing.lateFill != 0; opt.queueAheadMs = G->timing.queueAhead; opt.fillLeadMs = G->timing.fillLead;
    opt.inFramesPerXfer = G->timing.inK;   opt.inXfers = G->timing.inN;
    Engine::Callbacks cb;
    cb.clock = [](uint64_t pos, uint64_t host) {
        double s = (double)pos + kTimelineOffset;
        if (!G->gotFirstClock) { G->clock.reset(s, (double)host, HostTicksPerSecond() / G->rate); G->gotFirstClock = true; }
        else G->clock.update(s, (double)host);
    };
    cb.input = [](const float* d, uint32_t n, uint64_t pos) {
        uint64_t p = (pos + (uint64_t)kTimelineOffset) % kRingFrames;
        uint32_t first = std::min<uint32_t>(n, kRingFrames - (uint32_t)p);
        memcpy(G->inRing + p * 2, d, first * 8);
        if (n > first) memcpy(G->inRing, d + first * 2, (n - first) * 8);
        G->hiCaptured.store((double)pos + kTimelineOffset + n, std::memory_order_release);
    };
    cb.output = [](float* d, uint32_t n, uint64_t pos) {
        uint64_t p = (pos + (uint64_t)kTimelineOffset) % kRingFrames;
        if (G->halWrote.load(std::memory_order_acquire)) {
            double need = (double)pos + kTimelineOffset + n, have = G->hiWritten.load(std::memory_order_acquire);
            if (have < need) {
                G->outLate++;
                int sh = (int)std::min<double>(n, need - have);
                int m = G->outLateMax.load(); while (sh > m && !G->outLateMax.compare_exchange_weak(m, sh)) {}
            }
        }
        float gain = VolumeGain();
        for (uint32_t i = 0; i < n; ++i) {
            float* r = G->outRing + ((p + i) % kRingFrames) * 2;
            d[2 * i] = r[0] * gain; d[2 * i + 1] = r[1] * gain;
            r[0] = r[1] = 0.f;                     // consumed: underruns play silence, never stale audio
        }
    };
    cb.event = [](const std::string& m) { os_log(Log(), "stream: %{public}s", m.c_str()); };
    std::string err;
    bool started = false;
    @try { started = G->engine.Start(G->dev, G->cfg, opt, cb, &err); }
    @catch (NSException* ex) { err = std::string("exception: ") + (ex.reason.UTF8String ?: "?"); }
    if (!started) {
        os_log_error(Log(), "StartIO failed: %{public}s", err.c_str());
        G->ioClients = 0;
        return kAudioHardwareNotRunningError;
    }
    os_log(Log(), "IO started: %u Hz, out queue %u ms, safety out %u in %u, latency out %u in %u",
           G->rate, G->timing.outLead, G->timing.outSafety, G->timing.inSafety, G->timing.outLatency, G->timing.inLatency);
    Changed(kObjDevice, {A(kAudioDevicePropertyDeviceIsRunning)});
    return 0;
}
static OSStatus StopIO(AudioServerPlugInDriverRef, AudioObjectID obj, UInt32) {
    std::lock_guard<std::recursive_mutex> g(G->mtx);
    if (obj != kObjDevice) return kAudioHardwareBadObjectError;
    if (G->ioClients == 0) return 0;
    if (--G->ioClients == 0) {
        G->engine.Stop();
        os_log(Log(), "IO stopped");
        Changed(kObjDevice, {A(kAudioDevicePropertyDeviceIsRunning)});
    }
    return 0;
}
static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef, AudioObjectID, UInt32, Float64* outSample, UInt64* outHost, UInt64* outSeed) {
    double now = (double)HostNow();
    double s = G->clock.sampleForHost(now);
    double zs = std::floor(s / kRingFrames) * kRingFrames;
    *outSample = zs;
    *outHost = (UInt64)G->clock.hostForSample(zs);
    *outSeed = G->clock.seed();
    return 0;
}
static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32 op, Boolean* will, Boolean* inPlace) {
    *will = op == kAudioServerPlugInIOOperationReadInput || op == kAudioServerPlugInIOOperationWriteMix;
    *inPlace = true;
    return 0;
}
static OSStatus BeginIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo*) { return 0; }
static OSStatus DoIOOperation(AudioServerPlugInDriverRef, AudioObjectID, AudioObjectID stream, UInt32, UInt32 op, UInt32 frames,
                              const AudioServerPlugInIOCycleInfo* cycle, void* mainBuf, void*) {
    if (!mainBuf) return 0;
    float* buf = (float*)mainBuf;
    if (op == kAudioServerPlugInIOOperationReadInput && stream == kObjStreamIn) {
        uint64_t p = (uint64_t)std::llround(cycle->mInputTime.mSampleTime) % kRingFrames;
        uint32_t first = std::min<uint32_t>(frames, kRingFrames - (uint32_t)p);
        memcpy(buf, G->inRing + p * 2, first * 8);
        if (frames > first) memcpy(buf + first * 2, G->inRing, (frames - first) * 8);
        double need = cycle->mInputTime.mSampleTime + frames, have = G->hiCaptured.load(std::memory_order_acquire);
        if (have > 0 && have < need) {
            G->inLate++;
            int sh = (int)std::min<double>(frames, need - have);
            int m = G->inLateMax.load(); while (sh > m && !G->inLateMax.compare_exchange_weak(m, sh)) {}
        }
    } else if (op == kAudioServerPlugInIOOperationWriteMix && stream == kObjStreamOut) {
        uint64_t p = (uint64_t)std::llround(cycle->mOutputTime.mSampleTime) % kRingFrames;
        uint32_t first = std::min<uint32_t>(frames, kRingFrames - (uint32_t)p);
        memcpy(G->outRing + p * 2, buf, first * 8);
        if (frames > first) memcpy(G->outRing, buf + first * 2, (frames - first) * 8);
        double end = cycle->mOutputTime.mSampleTime + frames;
        if (end > G->hiWritten.load(std::memory_order_relaxed)) G->hiWritten.store(end, std::memory_order_release);
        G->halWrote.store(true, std::memory_order_release);
    }
    return 0;
}
static OSStatus EndIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo*) { return 0; }

static AudioServerPlugInDriverInterface gInterface = {
    nullptr, QueryInterface, AddRef, Release,
    Initialize, CreateDevice, DestroyDevice, AddDeviceClient, RemoveDeviceClient,
    PerformConfigChange, AbortConfigChange,
    HasProperty, IsPropertySettable, GetPropertyDataSize, GetPropertyData, SetPropertyData,
    StartIO, StopIO, GetZeroTimeStamp, WillDoIOOperation, BeginIOOperation, DoIOOperation, EndIOOperation,
};
static AudioServerPlugInDriverInterface* gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriverRef = &gInterfacePtr;

static HRESULT QueryInterface(void* drv, REFIID iid, LPVOID* out) {
    if (!out) return E_POINTER;
    CFUUIDRef req = CFUUIDCreateFromUUIDBytes(nullptr, iid);
    bool ok = CFEqual(req, IUnknownUUID) || CFEqual(req, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(req);
    if (!ok) { *out = nullptr; return E_NOINTERFACE; }
    ++G->refCount;
    *out = gDriverRef;
    (void)drv;
    return S_OK;
}

extern "C" __attribute__((visibility("default"))) void* UA25_Create(CFAllocatorRef, CFUUIDRef typeUUID) {
    if (!CFEqual(typeUUID, kAudioServerPlugInTypeUUID)) return nullptr;
    if (!G) {
        G = new State();
        // Keep the rings and state resident: a page fault under memory pressure stalls the
        // real-time path for tens of ms.
        if (mlock(G, sizeof(State)) != 0) os_log(Log(), "mlock of driver state failed (%d)", errno);
    }
    return gDriverRef;
}
