// UA25USB.mm — IOUSBHost implementation of device discovery, configuration,
// isochronous audio streaming and bulk MIDI for the Roland UA-25 (advanced mode).
#import <Foundation/Foundation.h>
#import <IOUSBHost/IOUSBHost.h>
#include "UA25USB.h"
#include <mach/mach_time.h>
#include <atomic>
#include <memory>
#include <mutex>
#include <vector>
#include <unistd.h>
#include <pthread.h>
#include <sys/mman.h>
#include <mach/mach.h>
#include <mach/thread_policy.h>

namespace ua25 {

// ---------------------------------------------------------------------------
// small helpers
// ---------------------------------------------------------------------------
uint64_t HostNow() { return mach_absolute_time(); }
double HostTicksPerSecond() {
    static double tps = [] { mach_timebase_info_data_t tb; mach_timebase_info(&tb); return 1e9 * (double)tb.denom / (double)tb.numer; }();
    return tps;
}
static std::string ErrStr(NSError* e, const char* what) {
    std::string s = what;
    if (e) { s += ": "; s += e.localizedDescription.UTF8String ?: "?"; s += " (0x"; char b[16]; snprintf(b, sizeof b, "%08x", (unsigned)e.code); s += b; s += ")"; }
    return s;
}
static uint32_t RegU32(io_registry_entry_t e, const char* key) {
    uint32_t v = 0;
    CFStringRef k = CFStringCreateWithCString(nullptr, key, kCFStringEncodingUTF8);
    CFTypeRef t = IORegistryEntryCreateCFProperty(e, k, kCFAllocatorDefault, 0);
    CFRelease(k);
    if (t) { if (CFGetTypeID(t) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)t, kCFNumberSInt32Type, &v); CFRelease(t); }
    return v;
}
static std::string RegStr(io_registry_entry_t e, const char* key) {
    std::string out;
    CFStringRef k = CFStringCreateWithCString(nullptr, key, kCFStringEncodingUTF8);
    CFTypeRef t = IORegistryEntryCreateCFProperty(e, k, kCFAllocatorDefault, 0);
    CFRelease(k);
    if (t) {
        if (CFGetTypeID(t) == CFStringGetTypeID()) { char b[256]; if (CFStringGetCString((CFStringRef)t, b, sizeof b, kCFStringEncodingUTF8)) out = b; }
        CFRelease(t);
    }
    return out;
}
static void DictSetU32(CFMutableDictionaryRef d, const char* key, uint32_t v) {
    CFStringRef k = CFStringCreateWithCString(nullptr, key, kCFStringEncodingUTF8);
    CFNumberRef n = CFNumberCreate(nullptr, kCFNumberSInt32Type, &v);
    CFDictionarySetValue(d, k, n); CFRelease(k); CFRelease(n);
}

// ---------------------------------------------------------------------------
// discovery / configuration
// ---------------------------------------------------------------------------
bool FindDevice(DeviceSummary& out, uint16_t productID) {
    CFMutableDictionaryRef m = IOServiceMatching("IOUSBHostDevice");
    DictSetU32(m, "idVendor", kVendorID);
    DictSetU32(m, "idProduct", productID);
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, m, &it) != KERN_SUCCESS) return false;  // consumes m
    io_service_t s = IOIteratorNext(it);
    IOObjectRelease(it);
    if (!s) return false;
    out = DeviceSummary{};
    out.service = s;
    IORegistryEntryGetRegistryEntryID(s, &out.registryID);
    out.locationID  = RegU32(s, "locationID");
    out.productID   = (uint16_t)RegU32(s, "idProduct");
    out.bcdDevice   = (uint16_t)RegU32(s, "bcdDevice");
    out.deviceClass = (uint8_t)RegU32(s, "bDeviceClass");
    out.product     = RegStr(s, "USB Product Name");
    out.serial      = RegStr(s, "USB Serial Number");
    return true;
}

static int CountInterfaces(io_service_t dev) {
    int n = 0;
    io_iterator_t it = 0;
    if (dev && IORegistryEntryGetChildIterator(dev, kIOServicePlane, &it) == KERN_SUCCESS) {
        io_service_t c;
        while ((c = IOIteratorNext(it))) { if (IOObjectConformsTo(c, "IOUSBHostInterface")) n++; IOObjectRelease(c); }
        IOObjectRelease(it);
    }
    return n;
}

bool EnsureConfigured(const DeviceSummary& dev, ConfigInfo* info, std::vector<uint8_t>* raw, bool* didConfigure, std::string* err) {
    if (didConfigure) *didConfigure = false;
    // Already usable? (interface nubs exist) -> nothing to do, don't touch the device.
    int before = CountInterfaces(dev.service);

    IOUSBHostDevice* d = nil;
    NSError* e = nil;
    // The device user client is exclusive; another of our components may hold it briefly.
    for (int attempt = 0; attempt < 20 && !d; ++attempt) {
        IOObjectRetain(dev.service);
        d = [[IOUSBHostDevice alloc] initWithIOService:dev.service options:IOUSBHostObjectInitOptionsNone queue:nil error:&e interestHandler:nil];
        if (!d) { IOObjectRelease(dev.service); usleep(100 * 1000); }
    }
    if (!d) { if (err) *err = ErrStr(e, "open IOUSBHostDevice"); return false; }

    const IOUSBConfigurationDescriptor* cd = d.configurationDescriptor;
    int whileOpen = before;
    // configurationDescriptor can be non-nil while no interfaces are published, so decide
    // on the interfaces actually present, not on the descriptor.
    if (!cd || before == 0) {
        if (![d configureWithValue:1 matchInterfaces:YES error:&e]) {
            if (err) *err = ErrStr(e, "SET_CONFIGURATION(1)");
            [d destroy];
            return false;
        }
        if (didConfigure) *didConfigure = true;
        cd = d.configurationDescriptor;
        for (int w = 0; w < 40 && (whileOpen = CountInterfaces(dev.service)) == 0; ++w) usleep(50 * 1000);
    }
    bool ok = true;
    ConfigInfo tmp;
    if (cd) {
        const uint8_t* p = (const uint8_t*)cd;
        size_t total = (size_t)(p[2] | (p[3] << 8));
        if (raw) raw->assign(p, p + total);
        ok = ParseConfig(p, total, tmp);
        if (!ok && err) *err = "configuration descriptor has no UA-25 audio interfaces";
    } else {
        ok = false;
        if (err) *err = "no configuration descriptor after configure";
    }
    [d destroy];
    int afterClose = 0;
    for (int w = 0; w < 10; ++w) { afterClose = CountInterfaces(dev.service); if (afterClose) break; usleep(50 * 1000); }
    tmp.notes.push_back("interfaces published: " + std::to_string(before) + " before, " + std::to_string(whileOpen) +
                        " while device open, " + std::to_string(afterClose) + " after closing device");
    if (ok && afterClose == 0) {
        ok = false;
        if (err) *err = "device has no interfaces after configuration (" + tmp.notes.back() + ")";
    }
    if (info) *info = tmp;
    return ok;
}

io_service_t FindInterface(const DeviceSummary& dev, uint8_t ifNum, int timeoutMs) {
    // Walk the device's own children in the IOService plane. (An IOServiceMatching search
    // on idVendor/idProduct/bInterfaceNumber returns nothing: IOUSBHostFamily only accepts
    // the USB Common-Class matching combinations, which also require bConfigurationValue.)
    for (int waited = 0; ; waited += 50) {
        io_service_t found = 0;
        io_iterator_t it = 0;
        if (dev.service && IORegistryEntryGetChildIterator(dev.service, kIOServicePlane, &it) == KERN_SUCCESS) {
            io_service_t c;
            while ((c = IOIteratorNext(it))) {
                if (!found && IOObjectConformsTo(c, "IOUSBHostInterface") && RegU32(c, "bInterfaceNumber") == ifNum) found = c;
                else IOObjectRelease(c);
            }
            IOObjectRelease(it);
        }
        if (found || waited >= timeoutMs) return found;
        usleep(50 * 1000);
    }
}

static IOUSBHostInterface* OpenInterface(const DeviceSummary& dev, uint8_t ifNum, dispatch_queue_t q, std::string* err) {
    io_service_t s = FindInterface(dev, ifNum);
    if (!s) { if (err) *err = "interface " + std::to_string(ifNum) + " not found (device not configured?)"; return nil; }
    NSError* e = nil;
    IOUSBHostInterface* i = [[IOUSBHostInterface alloc] initWithIOService:s options:IOUSBHostObjectInitOptionsNone queue:q error:&e interestHandler:nil];
    if (!i) { IOObjectRelease(s); if (err) *err = ErrStr(e, ("open interface " + std::to_string(ifNum)).c_str()); }
    return i;
}

bool SendPassThru(const DeviceSummary& dev, int selector, bool enable, std::string* err, uint8_t fallbackIf) {
    IOUSBDeviceRequest req = { kReqTypeVendorOut, kReqPassThru, PassThruValue(selector, enable), 0, 0 };
    NSError* e = nil;
    std::string ierr;
    IOUSBHostInterface* i = OpenInterface(dev, fallbackIf, nil, &ierr);
    if (i) {
        BOOL ok = [i sendDeviceRequest:req data:nil bytesTransferred:nil completionTimeout:1.0 error:&e];
        [i destroy];
        if (ok) return true;
        ierr = ErrStr(e, "vendor request via interface");
    }
    // Fallback: through the device object (works when no other client owns it).
    IOObjectRetain(dev.service);
    IOUSBHostDevice* d = [[IOUSBHostDevice alloc] initWithIOService:dev.service options:IOUSBHostObjectInitOptionsNone queue:nil error:&e interestHandler:nil];
    if (!d) { IOObjectRelease(dev.service); if (err) *err = ierr + "; " + ErrStr(e, "open device"); return false; }
    BOOL ok = [d sendDeviceRequest:req data:nil bytesTransferred:nil completionTimeout:1.0 error:&e];
    [d destroy];
    if (!ok && err) *err = ierr + "; " + ErrStr(e, "vendor request via device");
    return ok;
}

// ---------------------------------------------------------------------------
// Engine
// ---------------------------------------------------------------------------
struct Xfer {
    NSMutableData* data = nil;
    std::vector<IOUSBHostIsochronousFrame> fr;   // one entry per 1 ms USB frame
    uint64_t frame = 0;                          // first USB frame of this transfer
    std::atomic<bool> busy{false};               // playback pool: owned by the controller
    std::atomic<int>  fillState{0};              // late-fill: 0 idle, 1 queued (silent), 2 filled
    uint32_t offsets[16] = {0};                  // late-fill: byte offset of each frame in data
    Xfer() = default;
    Xfer(const Xfer&) {}                         // for vector sizing only (never copied while in use)
};

struct Engine::Impl {
    dispatch_queue_t q = nil;        // capture interface: completions + all capture processing
    dispatch_queue_t qOut = nil;     // playback interface only: its completions are bookkeeping, so
                                     // enqueue calls from the RT feeder never wait behind capture work
    IOUSBHostInterface *ifOut = nil, *ifIn = nil;
    IOUSBHostPipe *pOut = nil, *pIn = nil;
    std::vector<Xfer> outX, inX;
    Callbacks cb;
    Options opt;
    ConfigInfo cfg;
    uint32_t rate = 0, mpOut = 0, mpIn = 0, kOut = 1, kIn = 1;
    bool implicitFb = false;
    std::atomic<bool> running{false};
    std::atomic<bool> stopping{false};
    std::atomic<int> pending{0};
    dispatch_semaphore_t drained = nil;

    // timeline / scheduling (queue-confined)
    uint64_t nextOutFrame = 0, nextInFrame = 0, posOut = 0, posIn = 0;
    NominalScheduler nomOut, nomIn;
    FeedbackFifo fb;
    double tpf = 0;                 // nominal host ticks per 1 ms USB frame
    uint64_t f0 = 0;                // first USB frame of the stream (timeline sample 0)
    // Playback timeline position of the start of USB frame f, for nominal packet sizing.
    // Derived from the frame number rather than accumulated, so skipped or failed transfers
    // can never shift playback relative to the capture timeline (v0.1.12 bug: a failed
    // enqueue advanced the position but not the frame -> permanent offset -> distortion).
    // floor((f - f0) * rate / 1000) reproduces Roland's 44/45 pattern exactly.
    uint64_t posForFrame(uint64_t f) const { return f <= f0 ? 0 : (uint64_t)(((unsigned __int128)(f - f0) * rate) / 1000); }
    std::vector<float> tmp;
    Stats st;

    // Read the controller's frame counter now. Host time of the start of USB frame f is
    // t - (fn - f + 0.5) * tpf: closed loop, so no drift between the USB and host clocks.
    // The reading lands somewhere inside the current frame (0..1 ms of uniform jitter);
    // ClockEstimator's phase loop averages that out.
    void readFrameClock(uint64_t& fn, double& t) {
        IOUSBHostObject* o = ifIn ?: ifOut;
        IOUSBHostTime ht = 0;
        fn = [o frameNumberWithTime:&ht];
        t = (double)ht;
    }
    double hostOfFrame(uint64_t f, uint64_t fn, double t) const { return t - ((double)(int64_t)(fn - f) + 0.5) * tpf; }
    uint64_t currentFrame() { uint64_t fn; double t; readFrameClock(fn, t); return fn; }
    // Earliest frame a new transfer can safely be scheduled on.
    uint64_t safeStartFrame(uint32_t k) { return currentFrame() + 2 + k / 2; }

    // --- capture ---------------------------------------------------------
    void submitIn(size_t idx) {
        Xfer& x = inX[idx];
        for (int tries = 0; tries < 3; ++tries) {
            x.frame = nextInFrame;
            for (auto& f : x.fr) { f.status = kIOReturnInvalid; f.requestCount = mpIn; f.completeCount = 0; f.timeStamp = 0; }
            NSError* e = nil;
            pending++;
            BOOL ok = [pIn enqueueIORequestWithData:x.data frameList:x.fr.data() frameListCount:x.fr.size() firstFrameNumber:x.frame error:&e
                                 completionHandler:^(IOReturn status, IOUSBHostIsochronousFrame frameList[]) { (void)frameList; this->onIn(idx, status); }];
            if (ok) { nextInFrame += kIn; return; }
            pending--;
            resyncIn();
        }
        st.inErrors++;
        if (cb.event) cb.event("capture: could not enqueue transfer");
    }
    void resyncIn() {
        uint64_t now = safeStartFrame(kIn);
        if (now > nextInFrame) {
            uint64_t fn; double t; readFrameClock(fn, t);
            // keep the timeline continuous: account the skipped frames as silence
            for (uint64_t f = nextInFrame; f < now; ++f) {
                uint32_t c = nomIn.next();
                std::fill(tmp.begin(), tmp.begin() + c * 2, 0.f);
                if (cb.clock) cb.clock(posIn, (uint64_t)hostOfFrame(f, fn, t));
                if (cb.input) cb.input(tmp.data(), c, posIn);
                if (implicitFb) fb.push((uint16_t)c);
                posIn += c;
            }
            st.skippedFrames += now - nextInFrame;
            nextInFrame = now;
        }
        st.resyncs++;
        if (cb.event) cb.event("capture: transfer was late; resynchronised");
    }
    void onIn(size_t idx, IOReturn status) {
        if (stopping) { if (--pending == 0) dispatch_semaphore_signal(drained); return; }
        pending--;
        Xfer& x = inX[idx];
        uint64_t fn; double t; readFrameClock(fn, t);
        const uint8_t* base = (const uint8_t*)x.data.mutableBytes;
        for (uint32_t i = 0; i < kIn; ++i) {
            const IOUSBHostIsochronousFrame& f = x.fr[i];
            uint32_t c = f.completeCount / kBytesPerFrame;
            bool bad = (f.status != kIOReturnSuccess && f.status != kIOReturnUnderrun);
            if (bad || c == 0 || c > mpIn / kBytesPerFrame) {
                st.inErrors++;
                if (st.firstInError == 0) st.firstInError = (uint32_t)f.status;
                c = std::min(nomIn.next(), mpIn / kBytesPerFrame);   // never past tmp, even with a bogus descriptor
                std::fill(tmp.begin(), tmp.begin() + c * 2, 0.f);
            } else {
                nomIn.next();   // keep nominal phase in step
                S24ToFloat(base + (size_t)i * mpIn, tmp.data(), (size_t)c * 2);   // frame i data at i * requestCount
            }
            st.inPackets++; st.inFrames += c; st.lastInCount = c;
            if (c < st.minInCount) st.minInCount = c;
            if (c > st.maxInCount) st.maxInCount = c;
            if (cb.clock) cb.clock(posIn, (uint64_t)hostOfFrame(x.frame + i, fn, t));
            if (cb.input) cb.input(tmp.data(), c, posIn);
            if (implicitFb && pOut) fb.push((uint16_t)c);
            posIn += c;
        }
        int64_t late = (int64_t)fn - (int64_t)(x.frame + kIn);
        if (late > st.maxInLateMs) st.maxInLateMs = late;
        // slack: how many frames ahead of the bus our queue still is (min over the run)
        int64_t slack = (int64_t)nextInFrame - (int64_t)fn;
        if (slack < st.minInSlack) st.minInSlack = slack;
        (void)status;
        submitIn(idx);
    }

    // --- playback: late-fill mode (enqueue thread + RT fill thread) -------
    pthread_t enq = nullptr;
    std::atomic<uint64_t> qNextFrame{0};
    void enqueueAhead() {                             // enqueue thread: may block in the kernel
        uint64_t fn = currentFrame();
        uint64_t next = qNextFrame.load(std::memory_order_relaxed);
        if (next < fn + 2) {                          // fell behind (long stall): skip ahead
            uint64_t now = fn + 2;
            st.skippedFrames += now - next; st.resyncs++;
            next = now;
            if (cb.event) cb.event("playback: enqueue thread fell behind the bus; resynchronised");
        }
        int64_t ahead = (int64_t)next - (int64_t)fn;
        if (ahead < st.minQueueAheadMs) st.minQueueAheadMs = ahead;
        uint64_t target = fn + opt.queueAheadMs;
        uint32_t maxF = mpOut / kBytesPerFrame;
        while (next < target && rtRun.load(std::memory_order_acquire)) {
            size_t idx = SIZE_MAX;
            for (size_t i = 0; i < outX.size(); ++i) if (!outX[i].busy.load(std::memory_order_acquire)) { idx = i; break; }
            if (idx == SIZE_MAX) { st.poolExhausted++; break; }
            Xfer& x = outX[idx];
            uint8_t* base = (uint8_t*)x.data.mutableBytes;
            uint32_t off = 0;
            for (uint32_t i = 0; i < kOut; ++i) {     // sizes are a pure function of the frame number
                uint32_t n = std::min((uint32_t)(posForFrame(next + i + 1) - posForFrame(next + i)), maxF);
                IOUSBHostIsochronousFrame& f = x.fr[i];
                f.status = kIOReturnInvalid; f.requestCount = n * kBytesPerFrame; f.completeCount = 0; f.timeStamp = 0;
                x.offsets[i] = off; off += n * kBytesPerFrame;
            }
            memset(base, 0, off);                     // silence until the fill thread writes audio
            x.frame = next;
            x.busy.store(true, std::memory_order_release);
            x.fillState.store(1, std::memory_order_release);
            outPending++;
            NSError* e = nil;
            uint64_t t0 = mach_absolute_time();
            BOOL ok = [pOut enqueueIORequestWithData:x.data frameList:x.fr.data() frameListCount:x.fr.size() firstFrameNumber:x.frame error:&e
                                  completionHandler:^(IOReturn status, IOUSBHostIsochronousFrame frameList[]) { (void)frameList; this->onOut(idx, status); }];
            double us = (double)(mach_absolute_time() - t0) / HostTicksPerSecond() * 1e6;
            if (us > st.maxEnqueueUs) st.maxEnqueueUs = us;
            st.enqueueCalls++;
            if (us > 1000) st.enqueueOver1ms++;
            if (us > 5000) st.enqueueOver5ms++;
            if (!ok) {
                x.fillState.store(0, std::memory_order_release);
                x.busy.store(false, std::memory_order_release);
                outPending--;
                st.outErrors++;
                if (st.firstOutError == 0) st.firstOutError = (uint32_t)(e ? e.code : kIOReturnError);
                next = std::max(next, currentFrame() + 2);
                st.resyncs++;
                break;
            }
            next += kOut;
        }
        qNextFrame.store(next, std::memory_order_release);
    }
    // RT fill thread: never calls into the kernel except to read the frame counter.
    void fillDue() {
        uint64_t fn; double t; readFrameClock(fn, t);
        uint32_t maxF = mpOut / kBytesPerFrame;
        for (auto& x : outX) {
            if (x.fillState.load(std::memory_order_acquire) != 1) continue;
            uint64_t f = x.frame;
            if (f > fn + opt.fillLeadMs) continue;    // not due yet: fill as late as possible
            if (f + kOut <= fn) {                     // entirely on the bus already: nothing left to fill
                st.fillMisses++;
                x.fillState.store(2, std::memory_order_release);
                continue;
            }
            if (f <= fn) st.fillMisses++;             // first frame may already be going out; fill the rest
            int64_t slack = (int64_t)f - (int64_t)fn;
            if (slack < st.minFillSlackFrames) st.minFillSlackFrames = slack;
            uint8_t* base = (uint8_t*)x.data.mutableBytes;
            for (uint32_t i = 0; i < kOut; ++i) {
                uint64_t pos = posForFrame(f + i);
                uint32_t n = std::min((uint32_t)(posForFrame(f + i + 1) - pos), maxF);
                if (cb.output) cb.output(tmp.data(), n, pos); else std::fill(tmp.begin(), tmp.begin() + n * 2, 0.f);
                FloatToS24(tmp.data(), base + x.offsets[i], (size_t)n * 2);
                if (!pIn && cb.clock) cb.clock(pos, (uint64_t)hostOfFrame(f + i, fn, t));
                st.outFrames += n;
            }
            std::atomic_thread_fence(std::memory_order_seq_cst);   // data visible before the controller reads it
            x.fillState.store(2, std::memory_order_release);
        }
    }
    static void* EnqMain(void* arg) {
        Impl* m = (Impl*)arg;
        pthread_setname_np("com.sumilator.ua25.playback.enqueue");
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        while (m->rtRun.load(std::memory_order_acquire)) {
            @autoreleasepool { m->enqueueAhead(); }
            usleep(2000);
        }
        return nullptr;
    }

    // --- playback: real-time feeder thread -------------------------------
    pthread_t rt = nullptr;
    std::atomic<bool> rtRun{false};
    std::atomic<int> outPending{0};

    uint32_t nextOutCount() {
        uint16_t c = 0;
        if (implicitFb && pIn) {
            while (fb.size() > 64) fb.pop(c);         // output fell far behind; drop stale sizes
            if (fb.pop(c)) { nomOut.next(); return c; }
            st.fbUnderruns++;
        }
        return nomOut.next();
    }
    void fillOut(Xfer& x, uint64_t firstFrame, uint64_t fn, double t) {
        uint8_t* dst = (uint8_t*)x.data.mutableBytes;
        uint32_t maxF = mpOut / kBytesPerFrame;
        for (uint32_t i = 0; i < kOut; ++i) {
            uint32_t n;
            if (implicitFb && pIn) n = std::min(nextOutCount(), maxF);
            else {                                       // nominal: position is a function of the frame
                posOut = posForFrame(firstFrame + i);
                n = std::min((uint32_t)(posForFrame(firstFrame + i + 1) - posOut), maxF);
            }
            if (cb.output) cb.output(tmp.data(), n, posOut); else std::fill(tmp.begin(), tmp.begin() + n * 2, 0.f);
            FloatToS24(tmp.data(), dst, (size_t)n * 2);
            dst += n * kBytesPerFrame;                 // playback data is packed by requestCount
            IOUSBHostIsochronousFrame& f = x.fr[i];
            f.status = kIOReturnInvalid; f.requestCount = n * kBytesPerFrame; f.completeCount = 0; f.timeStamp = 0;
            if (!pIn && cb.clock) cb.clock(posOut, (uint64_t)hostOfFrame(firstFrame + i, fn, t));   // play-only: clock from playback
            posOut += n;
            st.outFrames += n;
        }
    }
    // Keep the playback queue `lead` frames ahead of the bus. Runs on the RT thread.
    void topUpOutput() {
        uint64_t fn; double t; readFrameClock(fn, t);
        if (nextOutFrame < fn + 2) {                   // we fell behind the bus: skip ahead
            uint64_t now = fn + 2;
            if (implicitFb && pIn) { for (uint64_t f = nextOutFrame; f < now; ++f) posOut += nomOut.next(); }
            st.skippedFrames += now - nextOutFrame;
            st.resyncs++;
            nextOutFrame = now;
            if (cb.event) cb.event("playback: feeder fell behind the bus; resynchronised");
        }
        int64_t slack = (int64_t)nextOutFrame - (int64_t)fn;
        if (slack < st.minOutSlack) st.minOutSlack = slack;
        uint64_t target = fn + opt.outLeadMs + kOut;
        while (nextOutFrame < target) {
            size_t idx = SIZE_MAX;
            for (size_t i = 0; i < outX.size(); ++i) if (!outX[i].busy.load(std::memory_order_acquire)) { idx = i; break; }
            if (idx == SIZE_MAX) { st.poolExhausted++; return; }
            Xfer& x = outX[idx];
            fillOut(x, nextOutFrame, fn, t);
            x.frame = nextOutFrame;
            x.busy.store(true, std::memory_order_release);
            outPending++;
            NSError* e = nil;
            uint64_t t0 = mach_absolute_time();
            BOOL ok = [pOut enqueueIORequestWithData:x.data frameList:x.fr.data() frameListCount:x.fr.size() firstFrameNumber:x.frame error:&e
                                  completionHandler:^(IOReturn status, IOUSBHostIsochronousFrame frameList[]) { (void)frameList; this->onOut(idx, status); }];
            double us = (double)(mach_absolute_time() - t0) / HostTicksPerSecond() * 1e6;
            if (us > st.maxEnqueueUs) st.maxEnqueueUs = us;
            st.enqueueCalls++;
            if (us > 1000) st.enqueueOver1ms++;
            if (us > 5000) st.enqueueOver5ms++;
            if (!ok) {
                x.busy.store(false, std::memory_order_release);
                outPending--;
                st.outErrors++;
                if (st.firstOutError == 0) st.firstOutError = (uint32_t)(e ? e.code : kIOReturnError);
                // Retry from a safe frame, measured *now* (fn may be stale after a long stall).
                // The fill is redone for the new frame, so the position stays tied to the frame.
                nextOutFrame = std::max(nextOutFrame, currentFrame() + 2);
                st.resyncs++;
                return;
            }
            nextOutFrame += kOut;
        }
    }
    void onOut(size_t idx, IOReturn status) {          // completion queue: only bookkeeping
        Xfer& x = outX[idx];
        if (!stopping) {
            uint64_t fn = currentFrame();
            int64_t late = (int64_t)fn - (int64_t)(x.frame + kOut);
            if (late > st.maxOutLateMs) st.maxOutLateMs = late;
            for (auto& f : x.fr) {
                if (f.status != kIOReturnSuccess) { st.outErrors++; if (st.firstOutError == 0) st.firstOutError = (uint32_t)f.status; }
                st.outPackets++;
            }
        }
        (void)status;
        x.fillState.store(0, std::memory_order_release);
        x.busy.store(false, std::memory_order_release);
        outPending--;
    }
    static bool MakeRealtime(double periodMs, double computeMs) {
        mach_timebase_info_data_t tb; mach_timebase_info(&tb);
        double ticksPerMs = 1e6 * (double)tb.denom / (double)tb.numer;
        thread_time_constraint_policy_data_t p;
        p.period = (uint32_t)(periodMs * ticksPerMs);
        p.computation = (uint32_t)(computeMs * ticksPerMs);
        p.constraint = (uint32_t)(periodMs * ticksPerMs);   // finish within the period
        p.preemptible = 1;
        return thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY,
                                 (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT) == KERN_SUCCESS;
    }
    static void* RtMain(void* arg) {
        Impl* m = (Impl*)arg;
        pthread_setname_np("com.sumilator.ua25.playback");
        // 1 ms period, up to 0.5 ms of work: a kernel enqueue call can take a few hundred us,
        // and a time-constraint thread that overruns its computation budget gets demoted.
        m->st.rtThread = MakeRealtime(1.0, 0.5);
        const uint64_t period = (uint64_t)(HostTicksPerSecond() / 1000.0);   // 1 ms
        uint64_t next = mach_absolute_time();
        while (m->rtRun.load(std::memory_order_acquire)) {
            uint64_t a = mach_absolute_time();
            @autoreleasepool { if (m->opt.lateFill) m->fillDue(); else m->topUpOutput(); }
            double us = (double)(mach_absolute_time() - a) / HostTicksPerSecond() * 1e6;
            if (us > m->st.maxTopUpUs) m->st.maxTopUpUs = us;
            next += period;
            uint64_t now = mach_absolute_time();
            if (now > next + period) { m->st.rtLateWakeups++; next = now; }
            mach_wait_until(next);
        }
        return nullptr;
    }
};

Engine::Engine() : d(new Impl) {}
Engine::~Engine() { Stop(); }
bool Engine::IsRunning() const { return d->running; }
uint32_t Engine::SampleRate() const { return d->rate; }
bool Engine::UsingImplicitFeedback() const { return d->implicitFb; }

Engine::Stats Engine::GetStats() const {
    __block Stats s;
    if (d->q) dispatch_sync(d->q, ^{ s = d->st; });
    return s;
}

bool Engine::Start(const DeviceSummary& dev, const ConfigInfo& cfg, const Options& opt, const Callbacks& cb, std::string* err) {
    if (d->running) return true;
    Impl& m = *d;
    m.cfg = cfg; m.opt = opt; m.cb = cb; m.st = Stats{};
    m.rate = cfg.rate();
    if (!m.rate) { if (err) *err = "unknown sample rate"; return false; }
    { std::string why; if (!ValidateFormat(cfg, &why)) { if (err) *err = "unsupported device format: " + why; return false; } }
    if (!m.q) {
        dispatch_queue_attr_t a = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        m.q = dispatch_queue_create("com.sumilator.ua25.usb.capture", a);
        m.qOut = dispatch_queue_create("com.sumilator.ua25.usb.playback", a);
    }
    m.drained = dispatch_semaphore_create(0);
    m.stopping = false; m.pending = 0;

    bool wantOut = opt.enableOutput && cfg.out.present;
    bool wantIn  = opt.enableInput  && cfg.in.present;
    m.implicitFb = wantOut && wantIn && !opt.lateFill &&
        (opt.sizing == Options::Sizing::Implicit ||
         (opt.sizing == Options::Sizing::Auto && cfg.out.syncType() == 1));
    if (!wantOut && !wantIn) { if (err) *err = "no audio interfaces to stream"; return false; }

    NSError* e = nil;
    auto fail = [&](const std::string& msg) { if (err) *err = msg; Stop(); return false; };
    if (wantOut) {
        m.ifOut = OpenInterface(dev, cfg.out.ifNum, m.qOut, err);
        if (!m.ifOut) return fail(err ? *err : "open playback interface");
        if (![m.ifOut selectAlternateSetting:cfg.out.alt error:&e]) return fail(ErrStr(e, "SET_INTERFACE playback alt 1"));
        m.pOut = [m.ifOut copyPipeWithAddress:cfg.out.ep error:&e];
        if (!m.pOut) return fail(ErrStr(e, "playback pipe"));
        m.mpOut = cfg.out.maxPacket;
    }
    if (wantIn) {
        m.ifIn = OpenInterface(dev, cfg.in.ifNum, m.q, err);
        if (!m.ifIn) return fail(err ? *err : "open capture interface");
        if (![m.ifIn selectAlternateSetting:cfg.in.alt error:&e]) return fail(ErrStr(e, "SET_INTERFACE capture alt 1"));
        m.pIn = [m.ifIn copyPipeWithAddress:cfg.in.ep error:&e];
        if (!m.pIn) return fail(ErrStr(e, "capture pipe"));
        m.mpIn = cfg.in.maxPacket;
    }
    uint32_t maxFrames = std::max(m.mpOut, m.mpIn) / kBytesPerFrame + 2;
    m.tmp.assign(maxFrames * 2, 0.f);
    mlock(m.tmp.data(), m.tmp.size() * sizeof(float));
    m.nomOut.reset(m.rate); m.nomIn.reset(m.rate); m.fb.clear();

    IOUSBHostObject* clk = m.ifIn ?: m.ifOut;
    m.kOut = std::max<uint32_t>(1, opt.outFramesPerXfer);
    m.kIn  = std::max<uint32_t>(1, opt.inFramesPerXfer);
    // Pool covers the lead (or queue-ahead) plus up to ~40 ms of late completions.
    uint32_t pool = ((opt.lateFill ? opt.queueAheadMs : opt.outLeadMs) + 40) / m.kOut + 2;
    if (opt.lateFill && m.kOut > 16) m.kOut = 16;
    m.outX = std::vector<Xfer>(wantOut ? pool : 0);
    m.inX = std::vector<Xfer>(wantIn ? std::max<uint32_t>(2, opt.inXfers) : 0);
    for (auto& x : m.outX) {
        x.fr.assign(m.kOut, IOUSBHostIsochronousFrame{});
        x.data = [clk ioDataWithCapacity:(NSUInteger)m.mpOut * m.kOut error:&e];
        if (!x.data) return fail(ErrStr(e, "ioData playback"));
        memset(x.data.mutableBytes, 0, (size_t)m.mpOut * m.kOut);
    }
    for (auto& x : m.inX) {
        x.fr.assign(m.kIn, IOUSBHostIsochronousFrame{});
        x.data = [clk ioDataWithCapacity:(NSUInteger)m.mpIn * m.kIn error:&e];
        if (!x.data) return fail(ErrStr(e, "ioData capture"));
    }

    m.running = true;
    __block bool ok = true;
    dispatch_sync(m.q, ^{
        uint64_t f0 = [clk frameNumberWithTime:nullptr] + 4 + std::max(m.kOut, m.kIn);   // first frame both directions start on
        m.f0 = f0;
        m.tpf = HostTicksPerSecond() / 1000.0;
        m.nextOutFrame = m.nextInFrame = f0;
        m.posOut = m.posIn = 0;
        // Linux sets QUIRK_FLAG_PLAYBACK_FIRST for Roland implicit-feedback devices.
        m.nextOutFrame = f0;
        m.qNextFrame = f0;
        if (m.pOut) { if (m.opt.lateFill) { m.rtRun = true; m.enqueueAhead(); m.rtRun = false; } else m.topUpOutput(); }   // prime (playback first)
        for (size_t i = 0; i < m.inX.size(); ++i)  m.submitIn(i);
        if (m.st.inErrors || m.st.outErrors) ok = false;
    });
    if (!ok) return fail("could not start isochronous streams");
    if (m.pOut) {
        m.rtRun = true;
        pthread_attr_t at; pthread_attr_init(&at);
        if (pthread_create(&m.rt, &at, Impl::RtMain, &m) != 0) { m.rtRun = false; m.rt = nullptr; pthread_attr_destroy(&at); return fail("could not start playback thread"); }
        if (m.opt.lateFill && pthread_create(&m.enq, &at, Impl::EnqMain, &m) != 0) { m.enq = nullptr; pthread_attr_destroy(&at); return fail("could not start enqueue thread"); }
        pthread_attr_destroy(&at);
    }
    return true;
}

void Engine::Stop() {
    Impl& m = *d;
    if (!m.ifOut && !m.ifIn) { m.running = false; return; }
    if (m.rt) { m.rtRun = false; pthread_join(m.rt, nullptr); m.rt = nullptr; }
    if (m.enq) { m.rtRun = false; pthread_join(m.enq, nullptr); m.enq = nullptr; }
    m.stopping = true;
    NSError* e = nil;
    if (m.pOut) [m.pOut abortWithOption:IOUSBHostAbortOptionSynchronous error:&e];
    for (int i = 0; i < 50 && m.outPending > 0; ++i) usleep(10 * 1000);
    if (m.pIn)  [m.pIn  abortWithOption:IOUSBHostAbortOptionSynchronous error:&e];
    if (m.pending > 0) dispatch_semaphore_wait(m.drained, dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC));
    if (m.q) dispatch_sync(m.q, ^{});
    if (m.qOut) dispatch_sync(m.qOut, ^{});
    if (m.ifOut) { [m.ifOut selectAlternateSetting:0 error:&e]; [m.ifOut destroy]; }
    if (m.ifIn)  { [m.ifIn  selectAlternateSetting:0 error:&e]; [m.ifIn destroy]; }
    m.pOut = m.pIn = nil; m.ifOut = m.ifIn = nil;
    m.outX.clear(); m.inX.clear();
    m.running = false;
}

bool Engine::SendVendorRequest(uint8_t bRequest, uint16_t wValue, uint16_t wIndex, std::string* err) {
    IOUSBHostInterface* i = d->ifOut ?: d->ifIn;
    if (!i) { if (err) *err = "engine not running"; return false; }
    IOUSBDeviceRequest req = { kReqTypeVendorOut, bRequest, wValue, wIndex, 0 };
    NSError* e = nil;
    BOOL ok = [i sendDeviceRequest:req data:nil bytesTransferred:nil completionTimeout:1.0 error:&e];
    if (!ok && err) *err = ErrStr(e, "vendor request");
    return ok;
}

// ---------------------------------------------------------------------------
// MidiPort
// ---------------------------------------------------------------------------
struct MidiPort::Impl {
    dispatch_queue_t q = nil;
    IOUSBHostInterface* iface = nil;
    IOUSBHostPipe *pIn = nil, *pOut = nil;
    std::vector<NSMutableData*> rxBufs;
    NSMutableData* txBuf = nil;
    uint32_t mpIn = 64, mpOut = 64;
    std::function<void(const uint8_t*, size_t, uint64_t)> rx;
    std::atomic<bool> closing{false};
    std::mutex txLock;
    UsbMidiEncoder enc;
    int errRun = 0;                                    // consecutive receive errors (touched only on q)
    std::shared_ptr<std::atomic<bool>> alive = std::make_shared<std::atomic<bool>>(true);

    void submitRx(size_t i) {
        if (closing) return;
        NSError* e = nil;
        [pIn enqueueIORequestWithData:rxBufs[i] completionTimeout:0 error:&e
                    completionHandler:^(IOReturn status, NSUInteger bytes) { this->onRx(i, status, bytes); }];
    }
    void onRx(size_t i, IOReturn status, NSUInteger bytes) {
        if (closing) return;
        uint64_t now = HostNow();
        if (status == kIOReturnSuccess && bytes >= 4) {
            uint8_t midi[256];
            size_t n = UsbMidiDecode((const uint8_t*)rxBufs[i].mutableBytes, std::min<NSUInteger>(bytes, rxBufs[i].length), midi, sizeof midi);
            if (n && rx) rx(midi, n, now);
            errRun = 0;
        } else if (status == kIOReturnSuccess) {
            errRun = 0;
        } else if (status == kIOReturnAborted) {
            return;                                    // pipe closed
        } else if (status == kIOReturnNoDevice || status == kIOReturnNotAttached || status == kIOReturnOffline) {
            return;                                    // device gone: wait for the removal notification
        } else {
            NSError* e = nil;
            [pIn clearStallWithError:&e];
            // Back off on persistent errors (sleep, flaky hub) so a sick device can't
            // spin a CPU core or flood the bus the user's other USB devices share.
            if (++errRun > 3) {
                int64_t ms = std::min<int64_t>(1000, 10LL << std::min(errRun - 4, 7));
                auto a = alive;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms * NSEC_PER_MSEC), q, ^{ if (*a) this->submitRx(i); });
                return;
            }
        }
        submitRx(i);
    }
};

MidiPort::MidiPort() : d(new Impl) {}
MidiPort::~MidiPort() { Close(); }
bool MidiPort::IsOpen() const { return d->iface != nil; }

bool MidiPort::Open(const DeviceSummary& dev, const ConfigInfo& cfg, std::function<void(const uint8_t*, size_t, uint64_t)> rx, std::string* err) {
    if (d->iface) return true;
    if (!cfg.midi.present) { if (err) *err = "no MIDI interface in configuration"; return false; }
    if (!d->q) {
        dispatch_queue_attr_t a = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        d->q = dispatch_queue_create("com.sumilator.ua25.midi", a);
    }
    d->closing = false;
    d->alive = std::make_shared<std::atomic<bool>>(true); d->errRun = 0;
    d->rx = std::move(rx);
    NSError* e = nil;
    d->iface = OpenInterface(dev, cfg.midi.ifNum, d->q, err);
    if (!d->iface) return false;
    if (![d->iface selectAlternateSetting:cfg.midi.alt error:&e]) { if (err) *err = ErrStr(e, "SET_INTERFACE MIDI alt 1"); Close(); return false; }
    d->pIn  = [d->iface copyPipeWithAddress:cfg.midi.epIn error:&e];
    d->pOut = [d->iface copyPipeWithAddress:cfg.midi.epOut error:&e];
    if (!d->pIn || !d->pOut) { if (err) *err = ErrStr(e, "MIDI pipes"); Close(); return false; }
    d->mpIn = cfg.midi.mpIn ? cfg.midi.mpIn : 64;
    d->mpOut = cfg.midi.mpOut ? cfg.midi.mpOut : 64;
    d->rxBufs.clear();
    for (int i = 0; i < 4; ++i) {
        // IOUSBHost io buffers have a fixed length (= capacity); -setLength: throws.
        NSMutableData* b = [d->iface ioDataWithCapacity:d->mpIn error:&e];
        if (!b) { if (err) *err = ErrStr(e, "MIDI ioData"); Close(); return false; }
        if (b.length < 4) { if (err) *err = "MIDI ioData has length " + std::to_string((unsigned)b.length); Close(); return false; }
        d->rxBufs.push_back(b);
    }
    d->txBuf = nil;   // playback buffers are allocated per send at the exact size
    d->enc.reset();
    for (size_t i = 0; i < d->rxBufs.size(); ++i) d->submitRx(i);
    // Measured on hardware: the first message sent straight after SET_INTERFACE is lost.
    usleep(50 * 1000);
    return true;
}

void MidiPort::Close() {
    if (!d->iface) return;
    d->closing = true;
    if (d->alive) *d->alive = false;
    NSError* e = nil;
    if (d->pIn)  [d->pIn abortWithOption:IOUSBHostAbortOptionSynchronous error:&e];
    if (d->pOut) [d->pOut abortWithOption:IOUSBHostAbortOptionSynchronous error:&e];
    if (d->q) dispatch_sync(d->q, ^{});
    [d->iface selectAlternateSetting:0 error:&e];
    [d->iface destroy];
    d->iface = nil; d->pIn = d->pOut = nil; d->rxBufs.clear(); d->txBuf = nil;
}

bool MidiPort::Send(const uint8_t* bytes, size_t n, std::string* err) {
    std::lock_guard<std::mutex> g(d->txLock);
    if (!d->pOut || !d->iface) { if (err) *err = "MIDI not open"; return false; }
    std::vector<uint8_t> pk(n * 4 + 16);
    size_t len = d->enc.encode(bytes, n, pk.data(), pk.size());
    size_t chunk = d->mpOut & ~3u;
    for (size_t o = 0; o < len; o += chunk) {
        size_t c = std::min(chunk, len - o);
        NSError* e = nil;
        // Fixed-length io buffer of exactly c bytes (never resized).
        NSMutableData* buf = [d->iface ioDataWithCapacity:c error:&e];
        if (!buf) { if (err) *err = ErrStr(e, "MIDI ioData"); return false; }
        memset(buf.mutableBytes, 0, buf.length);                  // zero packets pad if length > c (ignored by USB-MIDI)
        memcpy(buf.mutableBytes, pk.data() + o, std::min<size_t>(c, buf.length));
        NSUInteger done = 0;
        if (![d->pOut sendIORequestWithData:buf bytesTransferred:&done completionTimeout:1.0 error:&e]) {
            if (err) *err = ErrStr(e, "MIDI bulk out");
            [d->pOut clearStallWithError:nil];
            return false;
        }
    }
    return true;
}

} // namespace ua25
