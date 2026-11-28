// ua25_core.h — platform-independent pieces of the UA-25 native driver.
// Descriptor parsing, sample conversion, packet scheduling, clock estimation,
// USB-MIDI 1.0 event packet encode/decode. No macOS dependencies, so these
// can be unit-tested anywhere (see tests/core_tests.cpp).
//
// Protocol notes: docs/PROTOCOL.md
#pragma once
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

namespace ua25 {

constexpr const char* kVersion = "0.1.22";

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------
constexpr uint16_t kVendorID          = 0x0582;  // Roland
constexpr uint16_t kProductAdvanced   = 0x0074;  // UA-25, ADVANCE switch ON
constexpr uint16_t kProductCompliant  = 0x0073;  // UA-25, ADVANCE switch OFF (class compliant)
constexpr uint8_t  kAltActive         = 1;       // Roland: CPropsMidi::mAltsetComb == all 1
constexpr uint32_t kChannels          = 2;
constexpr uint32_t kBytesPerSample    = 3;       // S24_3LE
constexpr uint32_t kBytesPerFrame     = kChannels * kBytesPerSample;

// Vendor request (Roland CcHandler): input pass-through (hardware monitor)
constexpr uint8_t  kReqTypeVendorOut  = 0x40;
constexpr uint8_t  kReqPassThru       = 0x02;
inline uint16_t PassThruValue(int selector /*1=L,2=R*/, bool enable) {
    return (uint16_t)((selector & 0x7fff) | (enable ? 0x8000 : 0));
}

// Roland prefpane option tables (CUserProps) ---------------------------------
constexpr int kNumBufferSteps = 9;
constexpr double kBufferStepMs[kNumBufferSteps] = {1, 1.5, 2, 3, 4, 5.5, 7, 10, 15};
constexpr int kDefaultBufferIndex = 6;      // 7 ms. Roland's default was 4 ms (step 4); user-space
                                            // USB on an M1 needs step 6 to ride out kernel enqueue stalls.
constexpr int kRecMarginMin = 0, kRecMarginMax = 64, kDefaultRecMargin = 2;
constexpr int kRecTimingMin = -999, kRecTimingMax = 999, kDefaultRecTiming = 0;

// CHardDelayWave::m_usecHd — (rate, a, b); see PROTOCOL.md §7
struct HardDelay { uint32_t rate; int a_us; int b_us; };
constexpr HardDelay kHardDelay[] = { {44100, 4313, -1000}, {48000, 4209, -1000}, {96000, 3552, -1000} };
inline HardDelay HardDelayFor(uint32_t rate) {
    for (auto& h : kHardDelay) if (h.rate == rate) return h;
    return {rate, 1100, -1000};
}
// Roland's reported latencies, in frames, *excluding* buffering terms.
inline uint32_t RolandOutputHwLatency(uint32_t rate) {
    return (uint32_t)((uint64_t)rate * (uint32_t)(1100 + HardDelayFor(rate).b_us) / 1000000u);
}
inline int RolandInputHwLatency(uint32_t rate) {
    return (int)((int64_t)rate * (HardDelayFor(rate).a_us - 1100) / 1000000);
}

// ---------------------------------------------------------------------------
// Descriptor parsing
// ---------------------------------------------------------------------------
struct AudioIf {
    bool     present = false;
    uint8_t  ifNum = 0, alt = 0, ep = 0, epAttr = 0;
    uint16_t maxPacket = 0;
    uint32_t rate = 0;           // from FORMAT_TYPE tSamFreq, or packet-size fallback
    bool     rateFromDescriptor = false;
    uint8_t  channels = 2, subframe = 3, bits = 24;
    bool     isInput() const { return (ep & 0x80) != 0; }
    uint8_t  syncType() const { return (epAttr >> 2) & 3; }   // 1 async, 2 adaptive, 3 sync
};
struct MidiIf {
    bool     present = false;
    uint8_t  ifNum = 0, alt = 0, epIn = 0, epOut = 0;
    uint16_t mpIn = 0, mpOut = 0;
    bool     inIsInterrupt = false;
};
struct ConfigInfo {
    uint8_t configValue = 0;
    AudioIf out, in;
    MidiIf  midi;
    uint32_t rate() const { return in.present ? in.rate : (out.present ? out.rate : 0); }
    std::vector<std::string> notes;   // parser warnings / observations
};

// Linux create_uaxx_quirk fallback
inline uint32_t RateFromMaxPacket(uint16_t mp) {
    switch (mp) {
        case 0x120: return 44100;
        case 0x138: case 0x140: return 48000;
        case 0x258: case 0x260: return 96000;
        default: return 0;
    }
}

// Walk a full configuration descriptor (wTotalLength bytes).
inline bool ParseConfig(const uint8_t* d, size_t len, ConfigInfo& ci) {
    ci = ConfigInfo{};
    if (len < 9 || d[1] != 0x02) { ci.notes.push_back("not a configuration descriptor"); return false; }
    ci.configValue = d[5];
    size_t total = (size_t)(d[2] | (d[3] << 8));
    if (total < len) len = total;

    int curIf = -1, curAlt = -1, curClass = -1;
    AudioIf a{}; MidiIf m{};
    auto flush = [&]() {
        if (curIf < 0 || curAlt != kAltActive) return;
        if (curClass != 0xFF) { ci.notes.push_back("IF" + std::to_string(curIf) + " alt1 is not vendor class"); }
        if (a.present) {
            if (!a.rate) { a.rate = RateFromMaxPacket(a.maxPacket); a.rateFromDescriptor = false;
                           ci.notes.push_back("IF" + std::to_string(curIf) + ": no FORMAT_TYPE rate, using wMaxPacketSize"); }
            if (a.isInput()) ci.in = a; else ci.out = a;
        } else if (m.present) {
            ci.midi = m;
        }
    };
    for (size_t i = 0; i + 2 <= len; ) {
        uint8_t bl = d[i], ty = d[i + 1];
        if (bl < 2 || i + bl > len) { ci.notes.push_back("truncated descriptor"); break; }
        const uint8_t* p = d + i;
        if (ty == 0x04 && bl >= 9) {                         // INTERFACE
            flush();
            curIf = p[2]; curAlt = p[3]; curClass = p[5];
            a = AudioIf{}; m = MidiIf{};
            a.ifNum = m.ifNum = (uint8_t)curIf; a.alt = m.alt = (uint8_t)curAlt;
        } else if (ty == 0x24 && bl == 0x0B && p[2] == 0x02 && curAlt == kAltActive) {  // CS FORMAT_TYPE (Roland GetIFInfo)
            a.channels = p[4]; a.subframe = p[5]; a.bits = p[6];
            a.rate = (uint32_t)p[8] | ((uint32_t)p[9] << 8) | ((uint32_t)p[10] << 16);
            a.rateFromDescriptor = true;
        } else if (ty == 0x05 && bl >= 7 && curAlt == kAltActive) {   // ENDPOINT
            uint8_t addr = p[2], attr = p[3];
            uint16_t mp = (uint16_t)(p[4] | (p[5] << 8)) & 0x7FF;
            if ((attr & 3) == 1) {                            // isochronous -> audio
                a.present = true; a.ep = addr; a.epAttr = attr; a.maxPacket = mp;
            } else if ((attr & 3) == 2 || (attr & 3) == 3) { // bulk/interrupt -> MIDI (UA-25 alt 1: bulk OUT + interrupt IN)
                m.present = true;
                if (addr & 0x80) m.inIsInterrupt = (attr & 3) == 3;
                if (addr & 0x80) { m.epIn = addr; m.mpIn = mp; } else { m.epOut = addr; m.mpOut = mp; }
            }
        }
        i += bl;
    }
    flush();
    if (ci.midi.present && (!ci.midi.epIn || !ci.midi.epOut)) ci.notes.push_back("MIDI interface missing an endpoint");
    return ci.out.present || ci.in.present;
}

// Reject anything that isn't what a real UA-25 reports in ADVANCE mode, so a device that
// merely claims to be one (spoofed VID/PID) can't push the engine outside its buffers.
inline bool ValidateFormat(const ConfigInfo& ci, std::string* why = nullptr) {
    auto bad = [&](const char* m) { if (why) *why = m; return false; };
    uint32_t r = ci.rate();
    if (r != 44100 && r != 48000 && r != 96000) return bad("sample rate not 44.1/48/96 kHz");
    for (const AudioIf* a : {&ci.out, &ci.in}) {
        if (!a->present) continue;
        if (a->rateFromDescriptor && (a->channels != 2 || a->subframe != 3 || a->bits != 24))
            return bad("not 2-channel 24-bit");
        if (a->rate && a->rate != r) return bad("input and output rates differ");
        if (a->maxPacket < 6 || a->maxPacket > 1023) return bad("bad isochronous packet size");
    }
    return true;
}

// ---------------------------------------------------------------------------
// Sample conversion: S24_3LE <-> float32, interleaved stereo
// ---------------------------------------------------------------------------
inline void S24ToFloat(const uint8_t* src, float* dst, size_t samples) {
    constexpr float k = 1.0f / 8388608.0f;
    for (size_t i = 0; i < samples; ++i, src += 3) {
        int32_t v = (int32_t)(((uint32_t)src[0] << 8) | ((uint32_t)src[1] << 16) | ((uint32_t)src[2] << 24)) >> 8;
        dst[i] = (float)v * k;
    }
}
inline void FloatToS24(const float* src, uint8_t* dst, size_t samples, float gain = 1.0f) {
    for (size_t i = 0; i < samples; ++i, dst += 3) {
        float f = src[i] * gain;
        int32_t v;
        if (f != f) v = 0;                                  // NaN -> silence
        else if (f <= -1.0f) v = -8388608;
        else if (f >= 1.0f) v = 8388607;
        else v = (int32_t)lrintf(f * 8388607.0f);
        dst[0] = (uint8_t)v; dst[1] = (uint8_t)(v >> 8); dst[2] = (uint8_t)(v >> 16);
    }
}

// ---------------------------------------------------------------------------
// Roland's nominal per-frame scheduler (CkWaveIo::AltRunSub)
// ---------------------------------------------------------------------------
struct NominalScheduler {
    uint32_t base = 44, frac = 100, acc = 0;
    void reset(uint32_t rate) { base = rate / 1000; frac = rate % 1000; acc = 0; }
    uint32_t next() {
        acc += frac;
        if (acc > 999) { acc -= 1000; return base + 1; }
        return base;
    }
};

// Implicit-feedback FIFO: capture packet frame counts -> playback packet sizes.
// Lock-free single producer (capture completions) / single consumer (playback thread).
struct FeedbackFifo {
    static constexpr uint32_t N = 512;
    uint16_t v[N];
    std::atomic<uint32_t> r{0}, w{0};
    void clear() { r = 0; w = 0; }
    uint32_t size() const { return w.load(std::memory_order_acquire) - r.load(std::memory_order_acquire); }
    void push(uint16_t c) {                       // producer; drops the value if full
        uint32_t ww = w.load(std::memory_order_relaxed);
        if (ww - r.load(std::memory_order_acquire) >= N) return;
        v[ww % N] = c; w.store(ww + 1, std::memory_order_release);
    }
    bool pop(uint16_t& c) {                       // consumer
        uint32_t rr = r.load(std::memory_order_relaxed);
        if (rr == w.load(std::memory_order_acquire)) return false;
        c = v[rr % N]; r.store(rr + 1, std::memory_order_release); return true;
    }
};

// ---------------------------------------------------------------------------
// Clock estimator: maps sample positions <-> host time (mach ticks).
// Writer: USB completion queue. Readers: any thread (seqlock).
// ---------------------------------------------------------------------------
class ClockEstimator {
public:
    void reset(double sample, double host, double ticksPerSample) {
        begin(); s0_ = sample; h0_ = host; tps_ = ticksPerSample; seed_++; end();
        nominalTps_ = ticksPerSample; baseS_ = sample; baseH_ = host; haveBase_ = true;
    }
    // Feed one observation (sample position at the start of a USB frame, host time of that frame).
    void update(double sample, double host) {
        double s0, h0, tps; uint64_t seed; read(s0, h0, tps, seed);
        double pred = h0 + (sample - s0) * tps;
        double err = host - pred;
        // Observations are self-consistent however late they are delivered (each one reads
        // the frame counter), so only reset on a genuine jump. v0.1.19 reset at ~42 ms and
        // turned long system stalls (77 ms seen under memory pressure) into timeline glitches.
        double limit = nominalTps_ * rateHint * 0.25;   // 250 ms
        if (std::fabs(err) > limit) { reset(sample, host, nominalTps_); discontinuities_++; return; }
        // Rate: long baseline on raw observations (>= ~5 s), clamp to +-0.5 %.
        // Raw host times carry up to ~1 ms jitter, so this is only a coarse rate;
        // the phase loop below keeps the mapping locked regardless.
        if (haveBase_ && sample - baseS_ > 5.0 * samplesPerSecGuess()) {
            double meas = (host - baseH_) / (sample - baseS_);
            if (meas > nominalTps_ * 0.995 && meas < nominalTps_ * 1.005) tps += 0.5 * (meas - tps);
            baseS_ = sample; baseH_ = host;
        }
        begin(); s0_ = sample; h0_ = pred + 0.02 * err; tps_ = tps; end();
    }
    double hostForSample(double s) const { double s0, h0, t; uint64_t sd; read(s0, h0, t, sd); return h0 + (s - s0) * t; }
    double sampleForHost(double h) const { double s0, h0, t; uint64_t sd; read(s0, h0, t, sd); return s0 + (h - h0) / t; }
    uint64_t seed() const { double a, b, c; uint64_t sd; read(a, b, c, sd); return sd; }
    double ticksPerSample() const { double a, b, c; uint64_t sd; read(a, b, c, sd); return c; }
    uint64_t discontinuities() const { return discontinuities_; }
    void read(double& s0, double& h0, double& tps, uint64_t& seed) const {
        for (;;) {
            uint32_t a = seq_.load(std::memory_order_acquire);
            if (a & 1) continue;
            s0 = s0_; h0 = h0_; tps = tps_; seed = seed_;
            std::atomic_thread_fence(std::memory_order_acquire);
            if (seq_.load(std::memory_order_relaxed) == a) return;
        }
    }
public:
    double rateHint = 48000;   // nominal sample rate; sets the ~2 s rate-measurement baseline
private:
    double samplesPerSecGuess() const { return rateHint; }
    void begin() { seq_.fetch_add(1, std::memory_order_acq_rel); std::atomic_thread_fence(std::memory_order_release); }
    void end()   { std::atomic_thread_fence(std::memory_order_release); seq_.fetch_add(1, std::memory_order_release); }
    std::atomic<uint32_t> seq_{0};
    double s0_ = 0, h0_ = 0, tps_ = 1; uint64_t seed_ = 0;
    double nominalTps_ = 1, baseS_ = 0, baseH_ = 0; bool haveBase_ = false;
    uint64_t discontinuities_ = 0;
};

// ---------------------------------------------------------------------------
// USB-MIDI 1.0 event packets (cable 0)
// ---------------------------------------------------------------------------
inline int UsbMidiPayloadLen(uint8_t cin, uint8_t status) {
    switch (cin & 0xF) {
        case 0x2: case 0x6: case 0xC: case 0xD: return 2;
        case 0x3: case 0x4: case 0x7: case 0x8: case 0x9: case 0xA: case 0xB: case 0xE: return 3;
        case 0x5: case 0xF: return 1;
        case 0x0: case 0x1: default: (void)status; return 0;   // reserved / misc (ignored, like Linux)
    }
}

// Decode a buffer of 4-byte event packets into a raw MIDI byte stream.
inline size_t UsbMidiDecode(const uint8_t* in, size_t len, uint8_t* out, size_t outCap) {
    size_t o = 0;
    for (size_t i = 0; i + 4 <= len; i += 4) {
        uint8_t h = in[i];
        if (h == 0 && in[i+1] == 0 && in[i+2] == 0 && in[i+3] == 0) continue;  // padding
        int n = UsbMidiPayloadLen(h & 0xF, in[i + 1]);
        for (int k = 0; k < n && o < outCap; ++k) out[o++] = in[i + 1 + k];
    }
    return o;
}

// Stateful encoder: raw MIDI bytes -> 4-byte event packets. Handles running
// status, SysEx (CIN 4/5/6/7), system common, and realtime interleaving.
class UsbMidiEncoder {
public:
    explicit UsbMidiEncoder(uint8_t cable = 0) : cable_((uint8_t)(cable << 4)) {}
    void reset() { running_ = 0; n_ = 0; need_ = 0; inSysex_ = false; }
    // Returns number of bytes written to out (multiple of 4).
    size_t encode(const uint8_t* in, size_t len, uint8_t* out, size_t outCap) {
        size_t o = 0;
        auto emit = [&](uint8_t cin, uint8_t a, uint8_t b, uint8_t c) {
            if (o + 4 <= outCap) { out[o] = cable_ | cin; out[o+1] = a; out[o+2] = b; out[o+3] = c; o += 4; }
        };
        for (size_t i = 0; i < len; ++i) {
            uint8_t x = in[i];
            if (x >= 0xF8) { emit(0xF, x, 0, 0); continue; }                // realtime, any time
            if (x == 0xF0) { inSysex_ = true; n_ = 0; buf_[n_++] = x; running_ = 0; continue; }
            if (x == 0xF7) {
                if (inSysex_) {
                    buf_[n_++] = x;
                    if (n_ == 1) emit(0x5, buf_[0], 0, 0);
                    else if (n_ == 2) emit(0x6, buf_[0], buf_[1], 0);
                    else emit(0x7, buf_[0], buf_[1], buf_[2]);
                    inSysex_ = false; n_ = 0;
                }
                continue;
            }
            if (x & 0x80) {                                                 // status byte
                if (inSysex_) { inSysex_ = false; n_ = 0; }                 // aborted sysex
                n_ = 0; buf_[n_++] = x;
                if (x < 0xF0) { running_ = x; need_ = ((x & 0xF0) == 0xC0 || (x & 0xF0) == 0xD0) ? 2 : 3; }
                else {
                    running_ = 0;
                    switch (x) {
                        case 0xF1: case 0xF3: need_ = 2; break;
                        case 0xF2: need_ = 3; break;
                        default: emit(0x5, x, 0, 0); n_ = 0; need_ = 0; break;     // F4/F5/F6 single byte
                    }
                }
                continue;
            }
            // data byte
            if (inSysex_) {
                buf_[n_++] = x;
                if (n_ == 3) { emit(0x4, buf_[0], buf_[1], buf_[2]); n_ = 0; }
                continue;
            }
            if (n_ == 0) { if (!running_) continue; buf_[n_++] = running_; need_ = ((running_ & 0xF0) == 0xC0 || (running_ & 0xF0) == 0xD0) ? 2 : 3; }
            buf_[n_++] = x;
            if (n_ == need_) {
                uint8_t s = buf_[0];
                uint8_t cin = (s < 0xF0) ? (uint8_t)(s >> 4) : (need_ == 2 ? 0x2 : 0x3);
                emit(cin, buf_[0], buf_[1], need_ == 3 ? buf_[2] : 0);
                n_ = 0;
            }
        }
        return o;
    }
private:
    uint8_t cable_, running_ = 0, buf_[3] = {0,0,0}, n_ = 0, need_ = 0;
    bool inSysex_ = false;
};

} // namespace ua25
