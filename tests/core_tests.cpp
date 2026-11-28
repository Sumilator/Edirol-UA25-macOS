// Host-side unit tests for common/ua25_core.h (runs on Linux or macOS).
//   c++ -std=c++17 -O1 -I common tests/core_tests.cpp -o core_tests && ./core_tests
#include "ua25_core.h"
#include <cassert>
#include <cstdio>
using namespace ua25;

static int fails = 0;
#define CHECK(c) do { if (!(c)) { std::printf("FAIL %s:%d  %s\n", __FILE__, __LINE__, #c); fails++; } } while (0)

// Synthetic UA-25 advanced-mode configuration descriptor, shaped the way
// Roland's GetIFInfo expects (IF0 out / IF1 in with FORMAT_TYPE, IF2 MIDI).
static std::vector<uint8_t> MakeConfig(uint32_t rate, uint16_t mp) {
    std::vector<uint8_t> d = {9, 2, 0, 0, 3, 1, 0, 0x80, 50};
    auto ifc = [&](uint8_t n, uint8_t alt, uint8_t neps) { uint8_t x[] = {9, 4, n, alt, neps, 0xFF, 2, 0, 0}; d.insert(d.end(), x, x + 9); };
    auto fmt = [&]() { uint8_t x[] = {11, 0x24, 0x02, 1, 2, 3, 24, 1, (uint8_t)rate, (uint8_t)(rate >> 8), (uint8_t)(rate >> 16)}; d.insert(d.end(), x, x + 11); };
    auto ep = [&](uint8_t a, uint8_t attr, uint16_t m) { uint8_t x[] = {7, 5, a, attr, (uint8_t)m, (uint8_t)(m >> 8), 1}; d.insert(d.end(), x, x + 7); };
    ifc(0, 0, 0); ifc(0, 1, 1); fmt(); ep(0x01, 0x05, mp);
    ifc(1, 0, 0); ifc(1, 1, 1); fmt(); ep(0x82, 0x05, mp);
    ifc(2, 0, 0); ifc(2, 1, 2); ep(0x03, 0x02, 32); ep(0x84, 0x02, 32);
    d[2] = (uint8_t)d.size(); d[3] = (uint8_t)(d.size() >> 8);
    return d;
}

int main() {
    // --- descriptor parsing
    for (auto [rate, mp] : {std::pair<uint32_t, uint16_t>{44100, 0x120}, {48000, 0x138}, {96000, 0x258}}) {
        auto d = MakeConfig(rate, mp);
        ConfigInfo ci;
        CHECK(ParseConfig(d.data(), d.size(), ci));
        CHECK(ci.out.present && ci.in.present && ci.midi.present);
        CHECK(ci.out.ifNum == 0 && ci.in.ifNum == 1 && ci.midi.ifNum == 2);
        CHECK(ci.out.ep == 0x01 && ci.in.ep == 0x82);
        CHECK(ci.out.rate == rate && ci.in.rate == rate && ci.in.rateFromDescriptor);
        CHECK(ci.midi.epIn == 0x84 && ci.midi.epOut == 0x03);
        CHECK(RateFromMaxPacket(mp) == rate);
        CHECK(ValidateFormat(ci));
        // a device that only pretends to be a UA-25 must be refused
        ConfigInfo bad = ci; bad.in.rate = bad.out.rate = 16000000; CHECK(!ValidateFormat(bad));
        bad = ci; bad.in.channels = 8; CHECK(!ValidateFormat(bad));
        bad = ci; bad.out.maxPacket = 0; CHECK(!ValidateFormat(bad));
        bad = ci; bad.out.rate = 44100; bad.in.rate = 96000; CHECK(!ValidateFormat(bad));
    }
    // --- real UA-25 (fw 1.07, 48 kHz switch) configuration descriptor, captured 2026-11-21
    {
        const uint8_t real[] = {
            0x09,0x02,0x9b,0x00,0x03,0x01,0x00,0x80,0xf0,
            0x09,0x04,0x00,0x00,0x00,0xff,0x02,0x00,0x00,
            0x09,0x04,0x00,0x01,0x01,0xff,0x02,0x00,0x00,
            0x07,0x24,0x01,0x01,0x00,0x01,0x00,
            0x0b,0x24,0x02,0x01,0x02,0x03,0x18,0x01,0x80,0xbb,0x00,
            0x07,0x05,0x01,0x09,0x40,0x01,0x01,
            0x07,0x25,0x01,0x00,0x02,0x00,0x02,
            0x09,0x04,0x01,0x00,0x00,0xff,0x02,0x00,0x00,
            0x09,0x04,0x01,0x01,0x01,0xff,0x02,0x00,0x00,
            0x07,0x24,0x01,0x07,0x00,0x01,0x00,
            0x0b,0x24,0x02,0x01,0x02,0x03,0x18,0x01,0x80,0xbb,0x00,
            0x07,0x05,0x82,0x05,0x40,0x01,0x01,
            0x07,0x25,0x01,0x00,0x00,0x00,0x00,
            0x09,0x04,0x02,0x00,0x02,0xff,0x03,0x00,0x00,
            0x07,0x05,0x03,0x02,0x20,0x00,0x00,
            0x07,0x05,0x84,0x02,0x20,0x00,0x00,
            0x09,0x04,0x02,0x01,0x02,0xff,0x03,0x00,0x00,
            0x07,0x05,0x03,0x02,0x20,0x00,0x01,
            0x07,0x05,0x84,0x03,0x20,0x00,0x01 };
        ConfigInfo ci;
        CHECK(sizeof real == 155);
        CHECK(ParseConfig(real, sizeof real, ci));
        CHECK(ValidateFormat(ci));   // the real unit passes the spoof check
        CHECK(ci.out.present && ci.out.ep == 0x01 && ci.out.maxPacket == 320 && ci.out.rate == 48000 && ci.out.rateFromDescriptor);
        CHECK(ci.out.syncType() == 2);                         // playback: adaptive
        CHECK(ci.in.present && ci.in.ep == 0x82 && ci.in.maxPacket == 320 && ci.in.rate == 48000);
        CHECK(ci.in.syncType() == 1);                          // capture: async
        CHECK(ci.midi.present && ci.midi.alt == 1 && ci.midi.epOut == 0x03 && ci.midi.epIn == 0x84 && ci.midi.inIsInterrupt);
        CHECK(ci.midi.mpIn == 32 && ci.midi.mpOut == 32);
        CHECK(ci.notes.empty());
    }
    // --- S24 round trip
    {
        float in[6] = {0.f, 0.5f, -0.5f, 1.2f, -1.2f, 0.25f}, out[6];
        uint8_t b[18];
        FloatToS24(in, b, 6);
        S24ToFloat(b, out, 6);
        CHECK(std::fabs(out[1] - 0.5f) < 1e-6f && std::fabs(out[2] + 0.5f) < 1e-6f);
        CHECK(out[3] > 0.9999f && out[4] <= -1.0f && std::fabs(out[5] - 0.25f) < 1e-6f);
        CHECK(b[0] == 0 && b[1] == 0 && b[2] == 0);
        float nan = std::nanf(""); uint8_t z[3] = {1, 1, 1}; FloatToS24(&nan, z, 1); CHECK(z[0] == 0 && z[1] == 0 && z[2] == 0);
    }
    // --- nominal scheduler == Roland AltRunSub pattern
    {
        NominalScheduler s; s.reset(44100);
        uint32_t sum = 0, n45 = 0;
        for (int i = 0; i < 1000; ++i) { uint32_t n = s.next(); sum += n; n45 += (n == 45); }
        CHECK(sum == 44100 && n45 == 100);
        s.reset(48000); sum = 0; for (int i = 0; i < 1000; ++i) sum += s.next(); CHECK(sum == 48000);
        s.reset(96000); CHECK(s.next() == 96);
    }
    // --- clock estimator tracks a slightly fast device
    {
        ClockEstimator c; c.rateHint = 44100;
        double tps = 24e6 / 44100.0;              // 24 MHz host clock (Apple Silicon)
        double devRate = 44100 * 1.0001;          // device 100 ppm fast
        c.reset(0, 1000, tps);
        double S = 0;
        for (int f = 1; f < 20000; ++f) {        // 20 s of 1 ms frames
            S += devRate / 1000.0;
            double H = 1000 + f * 24000.0 + ((f * 7919) % 13 - 6) * 50.0;  // +-300 tick jitter
            c.update(S, H);
        }
        double expectTps = 24e6 / devRate;
        CHECK(std::fabs(c.ticksPerSample() - expectTps) / expectTps < 5e-5);
        double h = c.hostForSample(S);
        CHECK(std::fabs(h - (1000 + 19999 * 24000.0)) < 24000);  // within 1 ms
        CHECK(c.discontinuities() == 0);
    }
    // --- clock estimator under realistic conditions: 1 ms uniform jitter on every
    //     observation, USB frame clock 80 ppm slow vs host, device locked to USB SOF.
    //     The mapping must stay locked (no drift) for 2 minutes.
    {
        ClockEstimator c; c.rateHint = 44100;
        const double tick = 24e6, nominalTps = tick / 44100.0;
        const double frameTicks = 24000.0 * (1.0 + 80e-6);        // true length of a USB frame in host ticks
        uint32_t lcg = 12345;
        auto jitter = [&] { lcg = lcg * 1664525u + 1013904223u; return (lcg >> 8) / 16777216.0 * 24000.0; };  // 0..1 ms
        NominalScheduler ns; ns.reset(44100);
        double S = 0, worst = 0;
        c.reset(0, 0, nominalTps);
        for (int f = 0; f < 120000; ++f) {
            double trueH = f * frameTicks;                         // true start of frame f
            double obs = trueH + jitter() - 0.5 * 24000.0;        // engine's hostOfFrame(): reading inside frame, -0.5 ms
            c.update(S, obs);
            if (f > 5000) worst = std::max(worst, std::fabs(c.hostForSample(S) - trueH));
            S += ns.next();
        }
        std::printf("  clock lock: worst phase error after settling = %.1f us\n", worst / 24.0);
        CHECK(worst < 0.25 * 24000.0);                            // < 250 us
        CHECK(c.discontinuities() == 0);
        // zero-timestamp extrapolation over one ring period (16384 frames) stays accurate
        double back = S - 16384;
        double trueBack = (back / 44100.0) * 1000.0 * frameTicks;
        CHECK(std::fabs(c.hostForSample(back) - trueBack) < 0.3 * 24000.0);
    }
    // --- USB-MIDI encode/decode
    {
        UsbMidiEncoder e;
        uint8_t midi[] = {0x90, 60, 100, 62, 90, /*running status*/ 0xF8, /*rt*/ 0xC3, 5, 0xF0, 0x41, 0x10, 0x42, 0x12, 0xF7, 0xF2, 1, 2};
        uint8_t pk[64];
        size_t n = e.encode(midi, sizeof midi, pk, sizeof pk);
        // expected: 09 90 3c 64 | 09 90 3e 5a | 0f f8 00 00 | 0c c3 05 00 | 04 f0 41 10 | 07 42 12 f7 | 03 f2 01 02
        uint8_t exp[] = {0x09,0x90,60,100, 0x09,0x90,62,90, 0x0F,0xF8,0,0, 0x0C,0xC3,5,0, 0x04,0xF0,0x41,0x10, 0x07,0x42,0x12,0xF7, 0x03,0xF2,1,2};
        CHECK(n == sizeof exp && std::memcmp(pk, exp, n) == 0);
        uint8_t back[64];
        size_t m = UsbMidiDecode(pk, n, back, sizeof back);
        uint8_t expBack[] = {0x90,60,100, 0x90,62,90, 0xF8, 0xC3,5, 0xF0,0x41,0x10,0x42,0x12,0xF7, 0xF2,1,2};
        CHECK(m == sizeof expBack && std::memcmp(back, expBack, m) == 0);
        // sysex ending with 1 and 2 leftover bytes
        e.reset(); uint8_t s1[] = {0xF0, 1, 2, 3, 0xF7}; n = e.encode(s1, 5, pk, 64);
        CHECK(n == 8 && pk[0] == 0x04 && pk[4] == 0x06 && pk[5] == 3 && pk[6] == 0xF7);
        e.reset(); uint8_t s2[] = {0xF0, 1, 0xF7}; n = e.encode(s2, 3, pk, 64);
        CHECK(n == 4 && pk[0] == 0x07 && pk[3] == 0xF7);
    }
    CHECK(PassThruValue(1, true) == 0x8001 && PassThruValue(2, false) == 0x0002);
    CHECK(RolandOutputHwLatency(44100) == 4 && RolandInputHwLatency(44100) == 141);

    std::printf(fails ? "%d FAILED\n" : "all core tests passed\n", fails);
    return fails ? 1 : 0;
}
