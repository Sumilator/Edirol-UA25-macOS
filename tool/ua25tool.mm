// ua25tool — bench/diagnostic tool for the Roland UA-25 in ADVANCE mode.
// Talks to the hardware directly through IOUSBHost (no CoreAudio, no driver
// installed needed), so every protocol assumption can be verified on its own.
//
//   ua25tool info                      device + descriptor dump (configures if needed)
//   ua25tool stats   [sec]             stream silence, print packet/clock statistics
//   ua25tool tone    [sec] [hz] [dBFS] play a sine on both channels, meter the inputs
//   ua25tool record  <file.wav> [sec]  record 24-bit stereo WAV
//   ua25tool loopback [sec]            round-trip latency (cable OUT -> IN)
//   ua25tool thru    <left|right|both> <on|off>   hardware input pass-through request
//   ua25tool midi-monitor [sec]        print incoming MIDI
//   ua25tool midi-send <hex bytes...>  e.g.  ua25tool midi-send 90 3c 64
//   ua25tool midi-loop [count] [note]  MIDI OUT -> IN loopback test (cable OUT to IN)
// Options (before the command):  --nominal   force Roland's nominal packet sizes (default for the UA-25)
//                                --implicit  force implicit feedback (mirror capture packet sizes)
//                                --out K L   playback: K ms per transfer, kept L ms ahead of the bus (default 2 8)
//                                --in  K N   capture:  K ms per transfer, N transfers queued (default 4 8)
//                                --late-fill Q F  EXPERIMENTAL: queue Q ms ahead, fill F ms before the bus
#import <Foundation/Foundation.h>
#include "UA25USB.h"
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <mutex>
#include <signal.h>
#include <unistd.h>
#include <vector>
#include <algorithm>

using namespace ua25;

static std::atomic<bool> gQuit{false};
static void OnSig(int) { gQuit = true; }

static bool Open(DeviceSummary& dev, ConfigInfo& cfg, std::vector<uint8_t>* raw = nullptr, bool verbose = false) {
    if (!FindDevice(dev, kProductAdvanced)) {
        DeviceSummary c;
        if (FindDevice(c, kProductCompliant)) {
            fprintf(stderr, "Found UA-25 as 0582:0073 — the ADVANCE switch is OFF (class-compliant mode).\n"
                            "macOS already supports that mode. Turn ADVANCE on and replug to use this driver.\n");
            IOObjectRelease(c.service);
        } else {
            fprintf(stderr, "No UA-25 (0582:0074) found. Is it plugged in with ADVANCE on?\n");
        }
        return false;
    }
    std::string err; bool did = false;
    if (!EnsureConfigured(dev, &cfg, raw, &did, &err)) {
        fprintf(stderr, "configure failed: %s\n", err.c_str());
        for (auto& n : cfg.notes) fprintf(stderr, "  note: %s\n", n.c_str());
        return false;
    }
    if (verbose || did) printf("%s\n", did ? "Device was unconfigured — sent SET_CONFIGURATION(1)." : "Device already configured.");
    return true;
}

static void PrintAudioIf(const char* name, const AudioIf& a) {
    if (!a.present) { printf("  %-8s: (absent)\n", name); return; }
    printf("  %-8s: IF%u alt%u  EP 0x%02x (%s, sync=%s)  wMaxPacketSize=%u  rate=%u Hz (%s)  %uch %u-byte %u-bit\n",
           name, a.ifNum, a.alt, a.ep, (a.ep & 0x80) ? "IN" : "OUT",
           ((a.epAttr >> 2) & 3) == 1 ? "async" : ((a.epAttr >> 2) & 3) == 2 ? "adaptive" : ((a.epAttr >> 2) & 3) == 3 ? "sync" : "none",
           a.maxPacket, a.rate, a.rateFromDescriptor ? "FORMAT_TYPE descriptor" : "guessed from packet size",
           a.channels, a.subframe, a.bits);
}

static int CmdInfo() {
    DeviceSummary dev; ConfigInfo cfg; std::vector<uint8_t> raw;
    if (!Open(dev, cfg, &raw, true)) return 1;
    printf("Device: \"%s\"  0582:%04x  bcdDevice %04x  bDeviceClass 0x%02x  locationID 0x%08x  serial \"%s\"\n",
           dev.product.c_str(), dev.productID, dev.bcdDevice, dev.deviceClass, dev.locationID, dev.serial.c_str());
    printf("Configuration %u:\n", cfg.configValue);
    PrintAudioIf("playback", cfg.out);
    PrintAudioIf("capture", cfg.in);
    if (cfg.midi.present) printf("  %-8s: IF%u alt%u  %s IN 0x%02x (%u)  bulk OUT 0x%02x (%u)\n", "midi", cfg.midi.ifNum, cfg.midi.alt,
                                 cfg.midi.inIsInterrupt ? "interrupt" : "bulk", cfg.midi.epIn, cfg.midi.mpIn, cfg.midi.epOut, cfg.midi.mpOut);
    else printf("  %-8s: (absent)\n", "midi");
    for (auto& n : cfg.notes) printf("  note: %s\n", n.c_str());
    printf("Raw configuration descriptor (%zu bytes):\n", raw.size());
    for (size_t i = 0; i < raw.size(); ) {
        size_t bl = raw[i] ? raw[i] : 1;
        printf("   ");
        for (size_t k = 0; k < bl && i + k < raw.size(); ++k) printf(" %02x", raw[i + k]);
        printf("\n");
        i += bl;
    }
    IOObjectRelease(dev.service);
    return 0;
}

struct Run {
    DeviceSummary dev; ConfigInfo cfg; Engine eng; Engine::Options opt;
    std::mutex lk;
    // clock observations
    uint64_t firstPos = 0, lastPos = 0, firstHost = 0, lastHost = 0; bool haveClock = false;
    std::vector<std::string> events;
};

static bool StartRun(Run& r, Engine::Callbacks cb) {
    if (!Open(r.dev, r.cfg)) return false;
    auto userClock = cb.clock;
    cb.clock = [&r, userClock](uint64_t pos, uint64_t host) {
        if (!r.haveClock) { r.firstPos = pos; r.firstHost = host; r.haveClock = true; }
        r.lastPos = pos; r.lastHost = host;
        if (userClock) userClock(pos, host);
    };
    cb.event = [&r](const std::string& m) { std::lock_guard<std::mutex> g(r.lk); r.events.push_back(m); };
    std::string err;
    if (!r.eng.Start(r.dev, r.cfg, r.opt, cb, &err)) { fprintf(stderr, "start failed: %s\n", err.c_str()); return false; }
    if (r.opt.lateFill)
        printf("Streaming at %u Hz. EXPERIMENTAL late fill: %u ms transfers queued %u ms ahead, filled %u ms before the bus; capture %u x %u ms. Ctrl-C to stop.\n",
               r.cfg.rate(), r.opt.outFramesPerXfer, r.opt.queueAheadMs, r.opt.fillLeadMs, r.opt.inXfers, r.opt.inFramesPerXfer);
    else
    printf("Streaming at %u Hz (%s packet sizing). Playback %u ms transfers kept %u ms ahead (RT feeder), capture %u x %u ms. Ctrl-C to stop.\n",
           r.cfg.rate(), r.eng.UsingImplicitFeedback() ? "implicit-feedback" : "Roland nominal",
           r.opt.outFramesPerXfer, r.opt.outLeadMs, r.opt.inXfers, r.opt.inFramesPerXfer);
    return true;
}
static void FlushEvents(Run& r) {
    std::lock_guard<std::mutex> g(r.lk);
    std::vector<std::pair<std::string, int>> c;
    for (auto& e : r.events) { bool f = false; for (auto& p : c) if (p.first == e) { p.second++; f = true; } if (!f) c.push_back({e, 1}); }
    for (auto& p : c) printf("  ! %s (x%d)\n", p.first.c_str(), p.second);
    r.events.clear();
}
static void PrintStats(Run& r, int sec) {
    auto s = r.eng.GetStats();
    double rate = 0;
    if (r.haveClock && r.lastHost > r.firstHost)
        rate = (double)(r.lastPos - r.firstPos) / ((double)(r.lastHost - r.firstHost) / HostTicksPerSecond());
    printf("[%3ds] in %llu pk (count %u..%u, err %llu)  out %llu pk (err %llu)  resync %llu  skipped %llu fr  slack in %lld out %lld ms  rate %.2f Hz\n",
           sec, s.inPackets, s.minInCount == 0xFFFF ? 0 : s.minInCount, s.maxInCount, s.inErrors,
           s.outPackets, s.outErrors, s.resyncs, s.skippedFrames,
           s.minInSlack == INT64_MAX ? -1LL : (long long)s.minInSlack, s.minOutSlack == INT64_MAX ? -1LL : (long long)s.minOutSlack, rate);
    printf("        completion late (max): in %lld ms  out %lld ms   pool exhausted %llu  RT %s, late wake-ups %llu  max enqueue %.0f us, max feeder pass %.0f us\n",
           (long long)s.maxInLateMs, (long long)s.maxOutLateMs, s.poolExhausted, s.rtThread ? "yes" : "NO", s.rtLateWakeups, s.maxEnqueueUs, s.maxTopUpUs);
    printf("        enqueue calls %llu: >1 ms %llu, >5 ms %llu\n", s.enqueueCalls, s.enqueueOver1ms, s.enqueueOver5ms);
    if (r.opt.lateFill)
        printf("        late fill: misses %llu, closest fill %lld ms before the bus, queue stayed >= %lld ms ahead\n",
               s.fillMisses, s.minFillSlackFrames == INT64_MAX ? -1LL : (long long)s.minFillSlackFrames,
               s.minQueueAheadMs == INT64_MAX ? -1LL : (long long)s.minQueueAheadMs);
    if (s.firstInError || s.firstOutError) printf("        first frame error: in 0x%08x  out 0x%08x\n", s.firstInError, s.firstOutError);
    FlushEvents(r);
}

static int CmdStats(Run& r, int secs) {
    if (!StartRun(r, {})) return 1;
    for (int t = 1; t <= secs && !gQuit; ++t) { sleep(1); PrintStats(r, t); }
    r.eng.Stop();
    return 0;
}

static int CmdTone(Run& r, int secs, double hz, double dbfs) {
    std::atomic<float> peakL{0}, peakR{0};
    double amp = std::pow(10.0, dbfs / 20.0);
    uint32_t rate = 0;
    Engine::Callbacks cb;
    cb.output = [&](float* d, uint32_t n, uint64_t pos) {
        for (uint32_t i = 0; i < n; ++i) {
            float v = (float)(amp * std::sin(2.0 * M_PI * hz * (double)(pos + i) / (double)rate));
            d[2 * i] = d[2 * i + 1] = v;
        }
    };
    cb.input = [&](const float* d, uint32_t n, uint64_t) {
        float l = peakL, rr = peakR;
        for (uint32_t i = 0; i < n; ++i) { l = std::max(l, std::fabs(d[2 * i])); rr = std::max(rr, std::fabs(d[2 * i + 1])); }
        peakL = l; peakR = rr;
    };
    if (!Open(r.dev, r.cfg)) return 1;
    rate = r.cfg.rate();
    IOObjectRelease(r.dev.service);
    if (!StartRun(r, cb)) return 1;
    printf("Playing %.1f Hz at %.1f dBFS on both outputs.\n", hz, dbfs);
    for (int t = 1; t <= secs && !gQuit; ++t) {
        sleep(1);
        float l = peakL.exchange(0), rr = peakR.exchange(0);
        printf("  input peak  L %6.1f dBFS   R %6.1f dBFS\n", l > 0 ? 20 * std::log10(l) : -999.0, rr > 0 ? 20 * std::log10(rr) : -999.0);
        PrintStats(r, t);
    }
    r.eng.Stop();
    return 0;
}

static void W32(FILE* f, uint32_t v) { fwrite(&v, 4, 1, f); }
static void W16(FILE* f, uint16_t v) { fwrite(&v, 2, 1, f); }

static int CmdRecord(Run& r, const char* path, int secs) {
    FILE* f = fopen(path, "wb");
    if (!f) { perror(path); return 1; }
    std::mutex wl;
    std::vector<uint8_t> buf;
    uint64_t total = 0;
    Engine::Callbacks cb;
    cb.input = [&](const float* d, uint32_t n, uint64_t) {
        std::lock_guard<std::mutex> g(wl);
        size_t o = buf.size(); buf.resize(o + n * 6);
        FloatToS24(d, buf.data() + o, n * 2);
    };
    fwrite("RIFF\0\0\0\0WAVEfmt ", 1, 16, f);
    if (!Open(r.dev, r.cfg)) { fclose(f); return 1; }
    uint32_t rate = r.cfg.rate();
    IOObjectRelease(r.dev.service);
    W32(f, 16); W16(f, 1); W16(f, 2); W32(f, rate); W32(f, rate * 6); W16(f, 6); W16(f, 24);
    fwrite("data\0\0\0\0", 1, 8, f);
    r.opt.enableOutput = r.cfg.out.present;   // keep playback running (silence) — Roland always runs both
    if (!StartRun(r, cb)) { fclose(f); return 1; }
    for (int t = 1; t <= secs && !gQuit; ++t) {
        sleep(1);
        std::vector<uint8_t> chunk;
        { std::lock_guard<std::mutex> g(wl); chunk.swap(buf); }
        fwrite(chunk.data(), 1, chunk.size(), f); total += chunk.size();
        PrintStats(r, t);
    }
    r.eng.Stop();
    { std::lock_guard<std::mutex> g(wl); fwrite(buf.data(), 1, buf.size(), f); total += buf.size(); }
    fseek(f, 4, SEEK_SET); W32(f, (uint32_t)(36 + total));
    fseek(f, 40, SEEK_SET); W32(f, (uint32_t)total);
    fclose(f);
    printf("Wrote %s (%.2f s)\n", path, (double)total / 6.0 / rate);
    return 0;
}

static int CmdLoopback(Run& r, int secs) {
    if (!Open(r.dev, r.cfg)) return 1;
    uint32_t rate = r.cfg.rate();
    IOObjectRelease(r.dev.service);
    const uint64_t period = rate / 2;
    std::mutex ml;
    std::vector<int64_t> found;
    uint64_t armedFor = UINT64_MAX;
    Engine::Callbacks cb;
    cb.output = [&](float* d, uint32_t n, uint64_t pos) {
        for (uint32_t i = 0; i < n; ++i) {
            bool click = ((pos + i) % period) == 0 && pos + i > 0;
            d[2 * i] = d[2 * i + 1] = click ? 0.7f : 0.0f;
        }
    };
    cb.input = [&](const float* d, uint32_t n, uint64_t pos) {
        for (uint32_t i = 0; i < n; ++i) {
            uint64_t p = pos + i;
            uint64_t emitted = (p / period) * period;
            if (emitted == 0) continue;
            if (armedFor != emitted && (std::fabs(d[2 * i]) > 0.1f || std::fabs(d[2 * i + 1]) > 0.1f)) {
                armedFor = emitted;
                std::lock_guard<std::mutex> g(ml);
                found.push_back((int64_t)(p - emitted));
            }
        }
    };
    if (!StartRun(r, cb)) return 1;
    printf("Connect OUTPUT L/R to INPUT L/R (line level, input gain low). Clicks every 0.5 s.\n");
    for (int t = 1; t <= secs && !gQuit; ++t) { sleep(1); FlushEvents(r); }
    r.eng.Stop();
    std::vector<int64_t> v; { std::lock_guard<std::mutex> g(ml); v = found; }
    if (v.empty()) { printf("No clicks detected. Check the cable, input select switch and gain.\n"); return 1; }
    std::sort(v.begin(), v.end());
    int64_t med = v[v.size() / 2];
    printf("Detected %zu clicks. Round trip (USB timeline, out->in): median %lld frames = %.3f ms  (min %lld, max %lld)\n",
           v.size(), (long long)med, 1000.0 * med / rate, (long long)v.front(), (long long)v.back());
    printf("Roland's model of the same path: %d frames (in) + %u frames (out) = %d frames.\n",
           RolandInputHwLatency(rate), RolandOutputHwLatency(rate), RolandInputHwLatency(rate) + (int)RolandOutputHwLatency(rate));
    printf("If the HAL driver's recordings are offset, set Recording Timing to (Roland model − measured) = %lld.\n",
           (long long)(RolandInputHwLatency(rate) + (int)RolandOutputHwLatency(rate) - med));
    return 0;
}

static int CmdThru(const char* which, const char* state) {
    DeviceSummary dev; ConfigInfo cfg;
    if (!Open(dev, cfg)) return 1;
    bool on = !strcasecmp(state, "on") || !strcmp(state, "1");
    std::vector<int> sel;
    if (!strcasecmp(which, "left") || !strcasecmp(which, "l")) sel = {1};
    else if (!strcasecmp(which, "right") || !strcasecmp(which, "r")) sel = {2};
    else sel = {1, 2};
    int rc = 0;
    for (int s : sel) {
        std::string err;
        if (SendPassThru(dev, s, on, &err)) printf("pass-through %s %s: sent 0x40/0x02 wValue=0x%04x OK\n", s == 1 ? "Left" : "Right", on ? "ON" : "OFF", PassThruValue(s, on));
        else { printf("pass-through request failed: %s\n", err.c_str()); rc = 1; }
    }
    IOObjectRelease(dev.service);
    return rc;
}

static int CmdMidiMonitor(int secs) {
    DeviceSummary dev; ConfigInfo cfg;
    if (!Open(dev, cfg)) return 1;
    MidiPort mp; std::string err;
    if (!mp.Open(dev, cfg, [](const uint8_t* b, size_t n, uint64_t) {
            printf("MIDI IN:"); for (size_t i = 0; i < n; ++i) printf(" %02x", b[i]); printf("\n"); fflush(stdout);
        }, &err)) { fprintf(stderr, "%s\n", err.c_str()); return 1; }
    printf("Monitoring MIDI IN for %d s...\n", secs);
    for (int t = 0; t < secs * 10 && !gQuit; ++t) usleep(100000);
    mp.Close();
    IOObjectRelease(dev.service);
    return 0;
}

static int CmdMidiSend(int argc, char** argv) {
    std::vector<uint8_t> bytes;
    for (int i = 0; i < argc; ++i) bytes.push_back((uint8_t)strtoul(argv[i], nullptr, 16));
    if (bytes.empty()) { fprintf(stderr, "usage: ua25tool midi-send 90 3c 64\n"); return 2; }
    DeviceSummary dev; ConfigInfo cfg;
    if (!Open(dev, cfg)) return 1;
    MidiPort mp; std::string err;
    if (!mp.Open(dev, cfg, nullptr, &err)) { fprintf(stderr, "%s\n", err.c_str()); return 1; }
    bool ok = mp.Send(bytes.data(), bytes.size(), &err);
    if (ok) printf("sent %zu bytes\n", bytes.size()); else printf("send failed: %s\n", err.c_str());
    mp.Close();
    IOObjectRelease(dev.service);
    return ok ? 0 : 1;
}

// Cable UA-25 MIDI OUT -> MIDI IN. Sends note on/off pairs and counts the echoes.
static int CmdMidiLoop(int count, int note) {
    DeviceSummary dev; ConfigInfo cfg;
    if (!Open(dev, cfg)) return 1;
    MidiPort mp; std::string err;
    std::atomic<int> got{0};
    std::mutex pl; std::vector<uint8_t> seen;
    if (!mp.Open(dev, cfg, [&](const uint8_t* b, size_t n, uint64_t) {
            std::lock_guard<std::mutex> g(pl); seen.insert(seen.end(), b, b + n);
            for (size_t i = 0; i < n; ++i) if ((b[i] & 0xF0) == 0x90) got++;
        }, &err)) { fprintf(stderr, "%s\n", err.c_str()); IOObjectRelease(dev.service); return 1; }
    printf("Sending %d notes (note %d, ch 1) to MIDI OUT; listening on MIDI IN...\n", count, note);
    for (int i = 0; i < count && !gQuit; ++i) {
        uint8_t on[3] = {0x90, (uint8_t)note, 100}, off[3] = {0x80, (uint8_t)note, 0};
        if (!mp.Send(on, 3, &err)) { printf("send failed: %s\n", err.c_str()); break; }
        usleep(200000);
        mp.Send(off, 3, &err);
        usleep(300000);
    }
    usleep(300000);
    mp.Close();
    IOObjectRelease(dev.service);
    printf("Received %d of %d note-ons back.", got.load(), count);
    { std::lock_guard<std::mutex> g(pl);
      printf("  First bytes:"); for (size_t i = 0; i < seen.size() && i < 24; ++i) printf(" %02x", seen[i]); }
    printf("\n%s\n", got.load() == count ? "MIDI OUT and IN both work." :
           got.load() ? "Partial: some messages lost." :
           "Nothing came back: check the cable (OUT->IN). If it's right, MIDI OUT isn't transmitting.");
    return got.load() == count ? 0 : 1;
}

static void Usage() {
    fprintf(stderr,
        "ua25tool — Roland/EDIROL UA-25 (ADVANCE mode) USB bench tool\n"
        "  ua25tool [--nominal|--implicit] [--out K LEAD] [--in K N] [--late-fill QUEUE FILL] <command>\n"
        "  info | stats [sec] | tone [sec] [hz] [dBFS] | record <file.wav> [sec]\n"
        "  loopback [sec] | thru <left|right|both> <on|off>\n"
        "  midi-monitor [sec] | midi-send <hex...> | midi-loop [count] [note]  (cable OUT->IN)\n"
        "Stop the HAL driver first if it is streaming (quit audio apps): interfaces are exclusive.\n");
}

int main(int argc, char** argv) {
    @autoreleasepool {
        signal(SIGINT, OnSig);
        Run r;
        int i = 1;
        for (; i < argc && argv[i][0] == '-'; ++i) {
            if (!strcmp(argv[i], "--nominal")) r.opt.sizing = Engine::Options::Sizing::Nominal;
            else if (!strcmp(argv[i], "--implicit")) r.opt.sizing = Engine::Options::Sizing::Implicit;
            else if (!strcmp(argv[i], "--out") && i + 2 < argc) { r.opt.outFramesPerXfer = (uint32_t)atoi(argv[++i]); r.opt.outLeadMs = (uint32_t)atoi(argv[++i]); }
            else if (!strcmp(argv[i], "--late-fill") && i + 2 < argc) { r.opt.lateFill = true; r.opt.queueAheadMs = (uint32_t)atoi(argv[++i]); r.opt.fillLeadMs = (uint32_t)atoi(argv[++i]); }
            else if (!strcmp(argv[i], "--in") && i + 2 < argc)  { r.opt.inFramesPerXfer = (uint32_t)atoi(argv[++i]); r.opt.inXfers = (uint32_t)atoi(argv[++i]); }
            else { Usage(); return 2; }
        }
        if (i >= argc) { Usage(); return 2; }
        const char* cmd = argv[i++];
        auto arg = [&](int k, const char* def) { return i + k < argc ? argv[i + k] : def; };
        setvbuf(stdout, nullptr, _IOLBF, 0);
        printf("ua25tool %s\n", kVersion);
        if (!strcmp(cmd, "info")) return CmdInfo();
        if (!strcmp(cmd, "stats")) return CmdStats(r, atoi(arg(0, "10")));
        if (!strcmp(cmd, "tone")) return CmdTone(r, atoi(arg(0, "10")), atof(arg(1, "1000")), atof(arg(2, "-20")));
        if (!strcmp(cmd, "record")) { if (i >= argc) { Usage(); return 2; } return CmdRecord(r, argv[i], atoi(arg(1, "10"))); }
        if (!strcmp(cmd, "loopback")) return CmdLoopback(r, atoi(arg(0, "6")));
        if (!strcmp(cmd, "thru")) { if (i + 1 >= argc) { Usage(); return 2; } return CmdThru(argv[i], argv[i + 1]); }
        if (!strcmp(cmd, "midi-monitor")) return CmdMidiMonitor(atoi(arg(0, "30")));
        if (!strcmp(cmd, "midi-send")) return CmdMidiSend(argc - i, argv + i);
        if (!strcmp(cmd, "midi-loop")) return CmdMidiLoop(atoi(arg(0, "10")), atoi(arg(1, "60")));
        Usage();
        return 2;
    }
}
