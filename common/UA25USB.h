// UA25USB.h — macOS user-space USB access to the UA-25 (advanced mode) via IOUSBHost.
// Plain C++ interface (Objective-C++ implementation in UA25USB.mm) so it can be
// used from the HAL plug-in, the CoreMIDI driver and the command line tool.
#pragma once
#include "ua25_core.h"
#include <IOKit/IOKitLib.h>
#include <functional>
#include <memory>
#include <string>

namespace ua25 {

struct DeviceSummary {
    io_service_t service = 0;     // retained; caller releases with IOObjectRelease
    uint64_t     registryID = 0;
    uint32_t     locationID = 0;
    uint16_t     productID = 0, bcdDevice = 0;
    uint8_t      deviceClass = 0;
    std::string  product, serial;
};

// Find the first UA-25. productID: kProductAdvanced (default) or kProductCompliant.
bool FindDevice(DeviceSummary& out, uint16_t productID = kProductAdvanced);

// Open the device briefly; if it is unconfigured, SET_CONFIGURATION(1).
// Also returns the parsed configuration descriptor and its raw bytes.
// Never re-configures an already configured device (that would tear down
// interfaces other processes, e.g. MIDIServer, may have open).
bool EnsureConfigured(const DeviceSummary& dev, ConfigInfo* info, std::vector<uint8_t>* rawConfig,
                      bool* didConfigure, std::string* err);

// Locate the IOUSBHostInterface nub for interface number `ifNum` of this device
// (waits up to timeoutMs for it to appear after configuration). Retained.
io_service_t FindInterface(const DeviceSummary& dev, uint8_t ifNum, int timeoutMs = 2000);

// Vendor request 0x40/0x02 (input pass-through). Uses an open interface of the
// running engine if available, else opens interface `fallbackIf` briefly.
bool SendPassThru(const DeviceSummary& dev, int selector, bool enable, std::string* err, uint8_t fallbackIf = 0);

// Mach absolute time helpers
uint64_t HostNow();
double   HostTicksPerSecond();

// ---------------------------------------------------------------------------
// Isochronous audio engine (both directions, 1 ms packets).
// All callbacks run on one private high-priority serial dispatch queue.
// ---------------------------------------------------------------------------
class Engine {
public:
    struct Callbacks {
        // Captured audio, interleaved float stereo, starting at timeline sample `pos`.
        std::function<void(const float* data, uint32_t frames, uint64_t pos)> input;
        // Fill `frames` of interleaved float stereo for timeline sample `pos`.
        std::function<void(float* data, uint32_t frames, uint64_t pos)> output;
        // One observation per USB frame: timeline sample at frame start <-> host time.
        std::function<void(uint64_t pos, uint64_t hostTime)> clock;
        // Something went wrong (stream will try to recover by itself).
        std::function<void(const std::string& msg)> event;
    };
    struct Options {
        // Playback is fed by a real-time thread that keeps transfers queued `outLeadMs` ahead of
        // the bus, independent of completion latency. Transfers are outFramesPerXfer x 1 ms.
        uint32_t outFramesPerXfer = 2, outLeadMs = 8;
        // Capture is completion-driven: inXfers transfers of inFramesPerXfer x 1 ms stay queued.
        uint32_t inFramesPerXfer  = 4, inXfers  = 8;
        uint32_t outQueueMs() const { return lateFill ? fillLeadMs : outLeadMs; }
        // Experimental "queue ahead, fill late": an enqueue thread keeps silent transfers
        // queueAheadMs ahead of the bus; a real-time fill thread writes the audio into the
        // already-queued buffers fillLeadMs before they go out. Kernel enqueue stalls then no
        // longer limit latency. Requires nominal packet sizing (the UA-25's adaptive endpoint).
        bool     lateFill = false;
        uint32_t queueAheadMs = 100, fillLeadMs = 3;
        // Playback packet sizing. Auto: Roland's nominal pattern when the playback endpoint is
        // adaptive (the UA-25's is), implicit feedback (mirror capture sizes) when it is async.
        enum class Sizing { Auto, Nominal, Implicit } sizing = Sizing::Auto;
        bool     enableOutput = true, enableInput = true;
    };
    struct Stats {
        uint64_t inFrames = 0, outFrames = 0, inPackets = 0, outPackets = 0;
        uint64_t inErrors = 0, outErrors = 0, resyncs = 0, fbUnderruns = 0;
        uint32_t lastInCount = 0, minInCount = 0xFFFF, maxInCount = 0;
        uint64_t skippedFrames = 0;
        int64_t  minInSlack = INT64_MAX, minOutSlack = INT64_MAX;   // frames our queue stayed ahead of the bus
        uint32_t firstInError = 0, firstOutError = 0;               // first per-frame IOReturn seen
        int64_t  maxInLateMs = 0, maxOutLateMs = 0;  // worst completion delivery delay after a transfer's last frame
        uint64_t poolExhausted = 0, rtLateWakeups = 0; bool rtThread = false;
        double   maxEnqueueUs = 0, maxTopUpUs = 0;     // worst kernel enqueue call / whole feeder pass
        uint64_t fillMisses = 0;                       // late-fill: transfers that went out before being filled
        int64_t  minFillSlackFrames = INT64_MAX;       // late-fill: frames between filling and the bus
        int64_t  minQueueAheadMs = INT64_MAX;          // late-fill: how far ahead the enqueue thread stayed
        uint64_t enqueueCalls = 0, enqueueOver1ms = 0, enqueueOver5ms = 0;
    };

    Engine();
    ~Engine();
    bool Start(const DeviceSummary& dev, const ConfigInfo& cfg, const Options& opt, const Callbacks& cb, std::string* err);
    void Stop();
    bool IsRunning() const;
    Stats GetStats() const;
    uint32_t SampleRate() const;
    bool UsingImplicitFeedback() const;
    // Send a vendor request through the engine's open interface (when running).
    bool SendVendorRequest(uint8_t bRequest, uint16_t wValue, uint16_t wIndex, std::string* err);
private:
    struct Impl;
    std::unique_ptr<Impl> d;
};

// ---------------------------------------------------------------------------
// MIDI port (interface 2, bulk). Callbacks on a private serial queue.
// ---------------------------------------------------------------------------
class MidiPort {
public:
    MidiPort();
    ~MidiPort();
    bool Open(const DeviceSummary& dev, const ConfigInfo& cfg,
              std::function<void(const uint8_t* bytes, size_t n, uint64_t hostTime)> rx, std::string* err);
    void Close();
    bool IsOpen() const;
    bool Send(const uint8_t* bytes, size_t n, std::string* err);   // raw MIDI bytes
private:
    struct Impl;
    std::unique_ptr<Impl> d;
};

} // namespace ua25
