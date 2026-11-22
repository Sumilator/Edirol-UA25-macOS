// UA25MIDI.mm — CoreMIDI driver (version 2 interface) for the UA-25 MIDI IN/OUT
// in ADVANCE mode. Replaces Roland's RDUSB0074Midi.plugin + kext user client:
// talks to interface 2 (bulk IN/OUT, USB-MIDI 1.0 event packets) via IOUSBHost.
#import <Foundation/Foundation.h>
#include <CoreMIDI/CoreMIDI.h>
#include <CoreMIDI/MIDIDriver.h>
#include <IOKit/IOKitLib.h>
#include <os/log.h>
#include <mutex>
#include "UA25USB.h"

using namespace ua25;

static os_log_t Log() { static os_log_t l = os_log_create("com.sumilator.ua25", "midi"); return l; }

struct MidiDriver {
    MIDIDriverInterface* vtbl;          // must be first (COM layout)
    UInt32 refCount = 1;
    MIDIDeviceRef device = 0;
    MIDIEndpointRef source = 0, dest = 0;
    IONotificationPortRef port = nullptr;
    io_iterator_t addIt = 0, remIt = 0;
    std::mutex lk;
    MidiPort usb;
    DeviceSummary dev;
    bool attached = false;
};
static MidiDriver* Self(void* p) { return (MidiDriver*)p; }

// --------------------------------------------------------------------------
static CFStringRef const kTagKey = CFSTR("com.sumilator.ua25.driver");   // custom property marking our device
static CFStringRef const kTagValue = CFSTR("UA25-Native");

static void SetOffline(MidiDriver* d, bool off) {
    if (d->device) MIDIObjectSetIntegerProperty(d->device, kMIDIPropertyOffline, off ? 1 : 0);
}

static void EnsureMidiDevice(MidiDriver* d, MIDIDeviceListRef devList) {
    // Reuse the device we created in a previous session if the server kept it.
    ItemCount n = devList ? MIDIDeviceListGetNumberOfDevices(devList) : 0;
    for (ItemCount i = 0; i < n && !d->device; ++i) {
        MIDIDeviceRef dv = MIDIDeviceListGetDevice(devList, i);
        CFStringRef drvName = nullptr;
        if (MIDIObjectGetStringProperty(dv, kTagKey, &drvName) == noErr && drvName) {
            if (CFEqual(drvName, kTagValue)) d->device = dv;
            CFRelease(drvName);
        }
        if (!d->device) {                // fall back to model name match
            CFStringRef model = nullptr;
            if (MIDIObjectGetStringProperty(dv, kMIDIPropertyModel, &model) == noErr && model) {
                if (CFEqual(model, CFSTR("UA-25"))) d->device = dv;
                CFRelease(model);
            }
        }
    }
    if (!d->device) {
        if (MIDIDeviceCreate((MIDIDriverRef)d, CFSTR("UA-25"), CFSTR("EDIROL"), CFSTR("UA-25"), &d->device) != noErr) {
            os_log_error(Log(), "MIDIDeviceCreate failed");
            return;
        }
        MIDIObjectSetStringProperty(d->device, kTagKey, kTagValue);  // tag as ours
        MIDIEntityRef ent = 0;
        MIDIDeviceAddEntity(d->device, CFSTR("UA-25"), false, 1, 1, &ent);
        MIDISetupAddDevice(d->device);
    }
    MIDIEntityRef ent = MIDIDeviceGetEntity(d->device, 0);
    d->source = MIDIEntityGetSource(ent, 0);
    d->dest = MIDIEntityGetDestination(ent, 0);
    if (d->dest) MIDIEndpointSetRefCons(d->dest, d, nullptr);
}

static void AttachNow(MidiDriver* d);
static dispatch_queue_t WorkQueue() {
    static dispatch_queue_t q = dispatch_queue_create("com.sumilator.ua25.midi.attach", DISPATCH_QUEUE_SERIAL);
    return q;
}
// USB discovery/configuration can take a while (retries, waiting for interfaces); never do it
// on the MIDI server's main thread, and never let an Objective-C exception escape into it.
static void Attach(MidiDriver* d) {
    dispatch_async(WorkQueue(), ^{
        @try { AttachNow(d); }
        @catch (NSException* ex) { os_log_error(Log(), "attach exception: %{public}@ %{public}@", ex.name, ex.reason); }
    });
}
static void AttachNow(MidiDriver* d) {
    std::lock_guard<std::mutex> g(d->lk);
    if (d->attached) return;
    DeviceSummary dev; ConfigInfo cfg; std::string err; bool did = false;
    if (!FindDevice(dev)) return;
    if (!EnsureConfigured(dev, &cfg, nullptr, &did, &err)) { os_log_error(Log(), "configure: %{public}s", err.c_str()); IOObjectRelease(dev.service); return; }
    MIDIEndpointRef src = d->source;
    bool ok = d->usb.Open(dev, cfg, [src](const uint8_t* b, size_t n, uint64_t host) {
        Byte buf[1024];
        MIDIPacketList* pl = (MIDIPacketList*)buf;
        MIDIPacket* p = MIDIPacketListInit(pl);
        for (size_t o = 0; o < n && p; ) {
            size_t c = std::min<size_t>(n - o, 256);
            p = MIDIPacketListAdd(pl, sizeof buf, p, host, c, b + o);
            o += c;
        }
        if (src) MIDIReceived(src, pl);
    }, &err);
    if (!ok) { os_log_error(Log(), "open MIDI interface: %{public}s", err.c_str()); IOObjectRelease(dev.service); return; }
    if (d->dev.service) IOObjectRelease(d->dev.service);
    d->dev = dev;
    d->attached = true;
    SetOffline(d, false);
    os_log(Log(), "UA-25 MIDI attached%{public}s", did ? " (configured device)" : "");
}
static void Detach(MidiDriver* d) {
    std::lock_guard<std::mutex> g(d->lk);
    if (!d->attached) return;
    @try { d->usb.Close(); }
    @catch (NSException* ex) { os_log_error(Log(), "close exception: %{public}@", ex.reason); }
    d->attached = false;
    SetOffline(d, true);
    os_log(Log(), "UA-25 MIDI detached");
}

static void OnAdded(void* ref, io_iterator_t it) {
    io_service_t s; bool any = false;
    while ((s = IOIteratorNext(it))) { any = true; IOObjectRelease(s); }
    if (any) Attach(Self(ref));
}
static void OnRemoved(void* ref, io_iterator_t it) {
    MidiDriver* d = Self(ref);
    io_service_t s; bool ours = false;
    while ((s = IOIteratorNext(it))) { uint64_t id = 0; IORegistryEntryGetRegistryEntryID(s, &id); if (id == d->dev.registryID) ours = true; IOObjectRelease(s); }
    if (ours) Detach(d);
}
static CFMutableDictionaryRef Matching() {
    CFMutableDictionaryRef m = IOServiceMatching("IOUSBHostDevice");
    UInt32 vid = kVendorID, pid = kProductAdvanced;
    CFNumberRef v = CFNumberCreate(nullptr, kCFNumberSInt32Type, &vid), p = CFNumberCreate(nullptr, kCFNumberSInt32Type, &pid);
    CFDictionarySetValue(m, CFSTR("idVendor"), v); CFDictionarySetValue(m, CFSTR("idProduct"), p);
    CFRelease(v); CFRelease(p);
    return m;
}

// --------------------------------------------------------------------------
static HRESULT QueryInterface(void* self, REFIID iid, LPVOID* out);
static ULONG AddRef(void* self) { return ++Self(self)->refCount; }
static ULONG Release(void* self) {
    MidiDriver* d = Self(self);
    if (d->refCount > 0) --d->refCount;
    return d->refCount;                  // driver lives for the life of the server process
}
static OSStatus FindDevices(MIDIDriverRef, MIDIDeviceListRef) { return noErr; }   // v1 only
static OSStatus Start(MIDIDriverRef self, MIDIDeviceListRef devList) {
    MidiDriver* d = Self(self);
    EnsureMidiDevice(d, devList);
    SetOffline(d, true);
    d->port = IONotificationPortCreate(MACH_PORT_NULL);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), IONotificationPortGetRunLoopSource(d->port), kCFRunLoopDefaultMode);
    IOServiceAddMatchingNotification(d->port, kIOFirstMatchNotification, Matching(), OnAdded, d, &d->addIt);
    IOServiceAddMatchingNotification(d->port, kIOTerminatedNotification, Matching(), OnRemoved, d, &d->remIt);
    OnAdded(d, d->addIt);                // handles a device that is already connected
    OnRemoved(d, d->remIt);              // arms the termination notification
    return noErr;
}
static OSStatus Stop(MIDIDriverRef self) {
    MidiDriver* d = Self(self);
    Detach(d);
    if (d->addIt) { IOObjectRelease(d->addIt); d->addIt = 0; }
    if (d->remIt) { IOObjectRelease(d->remIt); d->remIt = 0; }
    if (d->port) {
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), IONotificationPortGetRunLoopSource(d->port), kCFRunLoopDefaultMode);
        IONotificationPortDestroy(d->port); d->port = nullptr;
    }
    return noErr;
}
static OSStatus Configure(MIDIDriverRef, MIDIDeviceRef) { return noErr; }
static OSStatus Send(MIDIDriverRef self, const MIDIPacketList* pl, void*, void*) {
    MidiDriver* d = Self(self);
    if (!d->attached) return noErr;
    const MIDIPacket* p = &pl->packet[0];
    for (UInt32 i = 0; i < pl->numPackets; ++i) {
        std::string err;
        @try {
            if (p->length && !d->usb.Send(p->data, p->length, &err)) os_log_error(Log(), "send: %{public}s", err.c_str());
        } @catch (NSException* ex) { os_log_error(Log(), "send exception: %{public}@", ex.reason); }
        p = MIDIPacketNext(p);
    }
    return noErr;
}
static OSStatus EnableSource(MIDIDriverRef, MIDIEndpointRef, Boolean) { return noErr; }
static OSStatus Flush(MIDIDriverRef, MIDIEndpointRef, void*, void*) { return noErr; }
static OSStatus Monitor(MIDIDriverRef, MIDIEndpointRef, const MIDIPacketList*) { return noErr; }

static MIDIDriverInterface gVtbl = {
    nullptr, QueryInterface, AddRef, Release,
    FindDevices, Start, Stop, Configure, Send, EnableSource, Flush, Monitor,
    nullptr, nullptr,   // SendPackets / MonitorEvents (MIDI 2.0 interface, unused)
};

static HRESULT QueryInterface(void* self, REFIID iid, LPVOID* out) {
    CFUUIDRef req = CFUUIDCreateFromUUIDBytes(nullptr, iid);
    bool ok = CFEqual(req, IUnknownUUID) || CFEqual(req, kMIDIDriverInterface2ID);
    CFRelease(req);
    if (!ok) { *out = nullptr; return E_NOINTERFACE; }
    AddRef(self);
    *out = self;
    return S_OK;
}

extern "C" __attribute__((visibility("default"))) void* UA25MIDI_Create(CFAllocatorRef, CFUUIDRef typeID) {
    if (!CFEqual(typeID, kMIDIDriverTypeID)) return nullptr;
    static MidiDriver* d = nullptr;
    if (!d) { d = new MidiDriver(); d->vtbl = &gVtbl; }
    return d;
}
