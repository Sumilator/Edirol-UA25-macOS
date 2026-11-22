// UA25Settings.mm — "UA-25 Driver Settings": a stand-alone replacement for Roland's
// RDUSB0074Pref.prefPane ("Driver Settings"), talking to the UA25-Native CoreAudio
// driver through its custom device property 'u25s'.
//
// Layout follows Roland's panel: Audio Buffer Size slider (Min/Max, 9 steps),
// Recording Margin and Recording Timing steppers, Default / Revert / Apply.
// Added: input pass-through L/R (Roland exposed these as "Thru" in Audio MIDI Setup),
// the experimental low-latency mode, and a live status line.
#import <Cocoa/Cocoa.h>
#include <CoreAudio/CoreAudio.h>
#include "ua25_core.h"

static const AudioObjectPropertySelector kPropSettings = 'u25s';

// ---------------------------------------------------------------------------
// CoreAudio access
// ---------------------------------------------------------------------------
static AudioObjectID FindUA25() {
    CFStringRef uid = CFSTR("UA25-Native");
    AudioObjectID dev = kAudioObjectUnknown;
    AudioValueTranslation t = { &uid, sizeof uid, &dev, sizeof dev };
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDeviceForUID, kAudioObjectPropertyScopeGlobal, 0 };
    UInt32 sz = sizeof t;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, nullptr, &sz, &t) != noErr) return kAudioObjectUnknown;
    return dev;
}
static NSDictionary* ReadSettings(AudioObjectID dev) {
    if (dev == kAudioObjectUnknown) return nil;
    AudioObjectPropertyAddress a = { kPropSettings, kAudioObjectPropertyScopeGlobal, 0 };
    CFPropertyListRef p = nullptr; UInt32 sz = sizeof p;
    if (AudioObjectGetPropertyData(dev, &a, 0, nullptr, &sz, &p) != noErr || !p) return nil;
    if (CFGetTypeID(p) != CFDictionaryGetTypeID()) { CFRelease(p); return nil; }
    return CFBridgingRelease(p);
}
static OSStatus WriteSettings(AudioObjectID dev, NSDictionary* changes) {
    AudioObjectPropertyAddress a = { kPropSettings, kAudioObjectPropertyScopeGlobal, 0 };
    CFPropertyListRef p = (__bridge CFPropertyListRef)changes;
    return AudioObjectSetPropertyData(dev, &a, 0, nullptr, sizeof p, &p);
}
static int IntOf(NSDictionary* d, NSString* k, int def = 0) { id v = d[k]; return [v respondsToSelector:@selector(intValue)] ? [v intValue] : def; }

// ---------------------------------------------------------------------------
// UI
// ---------------------------------------------------------------------------
@interface SettingsController : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property (strong) NSWindow* window;
@property (strong) NSTextField *status, *bufValue, *marginField, *timingField, *stats, *note;
@property (strong) NSSlider* bufSlider;
@property (strong) NSStepper *marginStepper, *timingStepper;
@property (strong) NSButton *thruL, *thruR, *lowLatency, *applyBtn, *revertBtn, *defaultBtn;
@property (strong) NSTimer* timer;
@property (assign) AudioObjectID dev;
@property (strong) NSDictionary* applied;     // last settings read from the driver
@property (nonatomic, assign) BOOL dirty;
@end

static NSTextField* Label(NSString* s, NSRect r, CGFloat size = 13, BOOL bold = NO) {
    NSTextField* t = [NSTextField labelWithString:s];
    t.frame = r;
    t.font = bold ? [NSFont boldSystemFontOfSize:size] : [NSFont systemFontOfSize:size];
    return t;
}

@implementation SettingsController

- (void)applicationDidFinishLaunching:(NSNotification*)n {
    NSRect fr = NSMakeRect(0, 0, 480, 430);
    self.window = [[NSWindow alloc] initWithContentRect:fr
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
                                                backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"UA-25 Driver Settings";
    self.window.delegate = self;
    NSView* v = self.window.contentView;

    [v addSubview:Label(@"Driver Settings", NSMakeRect(20, 390, 300, 22), 17, YES)];
    self.status = Label(@"", NSMakeRect(20, 366, 440, 18), 12);
    self.status.textColor = NSColor.secondaryLabelColor;
    [v addSubview:self.status];

    NSBox* box = [[NSBox alloc] initWithFrame:NSMakeRect(16, 132, 448, 226)];
    box.title = @"";
    box.boxType = NSBoxPrimary;
    [v addSubview:box];
    NSView* b = box.contentView;

    // Audio Buffer Size  (Roland: "Audio Buffer Size:" slider, "Min" / "Max", value in "ms")
    [b addSubview:Label(@"Audio Buffer Size:", NSMakeRect(12, 178, 160, 18))];
    self.bufSlider = [NSSlider sliderWithValue:ua25::kDefaultBufferIndex minValue:0 maxValue:ua25::kNumBufferSteps - 1
                                        target:self action:@selector(changed:)];
    self.bufSlider.frame = NSMakeRect(170, 176, 190, 24);
    self.bufSlider.numberOfTickMarks = ua25::kNumBufferSteps;
    self.bufSlider.allowsTickMarkValuesOnly = YES;
    [b addSubview:self.bufSlider];
    [b addSubview:Label(@"Min", NSMakeRect(170, 156, 40, 16), 11)];
    NSTextField* mx = Label(@"Max", NSMakeRect(330, 156, 30, 16), 11); mx.alignment = NSTextAlignmentRight; [b addSubview:mx];
    self.bufValue = Label(@"", NSMakeRect(368, 178, 64, 18));
    [b addSubview:self.bufValue];

    // Recording Margin
    [b addSubview:Label(@"Recording Margin:", NSMakeRect(12, 124, 160, 18))];
    self.marginField = [NSTextField textFieldWithString:@"2"];
    self.marginField.frame = NSMakeRect(170, 121, 60, 22);
    self.marginField.target = self; self.marginField.action = @selector(fieldChanged:);
    [b addSubview:self.marginField];
    self.marginStepper = [[NSStepper alloc] initWithFrame:NSMakeRect(234, 120, 19, 24)];
    self.marginStepper.minValue = ua25::kRecMarginMin; self.marginStepper.maxValue = ua25::kRecMarginMax; self.marginStepper.increment = 1;
    self.marginStepper.target = self; self.marginStepper.action = @selector(stepped:);
    [b addSubview:self.marginStepper];
    [b addSubview:Label(@"ms", NSMakeRect(258, 124, 30, 18))];

    // Recording Timing
    [b addSubview:Label(@"Recording Timing:", NSMakeRect(12, 88, 160, 18))];
    self.timingField = [NSTextField textFieldWithString:@"0"];
    self.timingField.frame = NSMakeRect(170, 85, 60, 22);
    self.timingField.target = self; self.timingField.action = @selector(fieldChanged:);
    [b addSubview:self.timingField];
    self.timingStepper = [[NSStepper alloc] initWithFrame:NSMakeRect(234, 84, 19, 24)];
    self.timingStepper.minValue = ua25::kRecTimingMin; self.timingStepper.maxValue = ua25::kRecTimingMax; self.timingStepper.increment = 1;
    self.timingStepper.target = self; self.timingStepper.action = @selector(stepped:);
    [b addSubview:self.timingStepper];
    [b addSubview:Label(@"samples", NSMakeRect(258, 88, 60, 18))];

    // Pass-through + low latency
    self.thruL = [NSButton checkboxWithTitle:@"Input pass-through L" target:self action:@selector(changed:)];
    self.thruL.frame = NSMakeRect(12, 48, 180, 20);
    self.thruR = [NSButton checkboxWithTitle:@"Input pass-through R" target:self action:@selector(changed:)];
    self.thruR.frame = NSMakeRect(200, 48, 180, 20);
    self.lowLatency = [NSButton checkboxWithTitle:@"Low latency mode (experimental)" target:self action:@selector(changed:)];
    self.lowLatency.frame = NSMakeRect(12, 14, 300, 20);
    [b addSubview:self.thruL]; [b addSubview:self.thruR]; [b addSubview:self.lowLatency];

    // Buttons (Roland: Default / Revert / Apply)
    self.defaultBtn = [NSButton buttonWithTitle:@"Default" target:self action:@selector(doDefault:)];
    self.defaultBtn.frame = NSMakeRect(20, 92, 90, 30);
    self.revertBtn = [NSButton buttonWithTitle:@"Revert" target:self action:@selector(doRevert:)];
    self.revertBtn.frame = NSMakeRect(274, 92, 90, 30);
    self.applyBtn = [NSButton buttonWithTitle:@"Apply" target:self action:@selector(doApply:)];
    self.applyBtn.frame = NSMakeRect(370, 92, 90, 30);
    self.applyBtn.keyEquivalent = @"\r";
    [v addSubview:self.defaultBtn]; [v addSubview:self.revertBtn]; [v addSubview:self.applyBtn];

    self.note = Label(@"", NSMakeRect(20, 52, 440, 34), 11);
    self.note.textColor = NSColor.secondaryLabelColor;
    self.note.maximumNumberOfLines = 2;
    self.note.cell.wraps = YES;
    [v addSubview:self.note];
    self.stats = Label(@"", NSMakeRect(20, 10, 440, 40), 10);
    self.stats.font = [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightRegular];
    self.stats.textColor = NSColor.secondaryLabelColor;
    self.stats.maximumNumberOfLines = 3;
    [v addSubview:self.stats];
    NSTextField* ver = Label([NSString stringWithFormat:@"Version %s", ua25::kVersion], NSMakeRect(330, 392, 130, 16), 11);
    ver.alignment = NSTextAlignmentRight; ver.textColor = NSColor.tertiaryLabelColor;
    [v addSubview:ver];

    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self reload];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
}

// --- state ---------------------------------------------------------------
- (void)setControlsEnabled:(BOOL)on {
    for (NSControl* c in @[self.bufSlider, self.marginField, self.marginStepper, self.timingField, self.timingStepper,
                           self.thruL, self.thruR, self.lowLatency, self.defaultBtn]) c.enabled = on;
}
- (void)showSettings:(NSDictionary*)d {
    int bi = std::min(std::max(IntOf(d, @"BufferIndex", ua25::kDefaultBufferIndex), 0), ua25::kNumBufferSteps - 1);
    self.bufSlider.integerValue = bi;
    self.marginStepper.integerValue = IntOf(d, @"RecMargin", ua25::kDefaultRecMargin);
    self.timingStepper.integerValue = IntOf(d, @"RecTiming", ua25::kDefaultRecTiming);
    self.thruL.state = IntOf(d, @"PassThruLeft") ? NSControlStateValueOn : NSControlStateValueOff;
    self.thruR.state = IntOf(d, @"PassThruRight") ? NSControlStateValueOn : NSControlStateValueOff;
    self.lowLatency.state = IntOf(d, @"LowLatency") ? NSControlStateValueOn : NSControlStateValueOff;
    [self syncLabels];
}
- (void)syncLabels {
    self.bufValue.stringValue = [NSString stringWithFormat:@"%g ms", ua25::kBufferStepMs[self.bufSlider.integerValue]];
    self.marginField.integerValue = self.marginStepper.integerValue;
    self.timingField.integerValue = self.timingStepper.integerValue;
}
- (void)setDirty:(BOOL)d {
    _dirty = d;
    self.applyBtn.enabled = d && self.dev != kAudioObjectUnknown;
    self.revertBtn.enabled = d;
    self.window.documentEdited = d;
}
- (NSDictionary*)currentChanges {
    return @{ @"BufferIndex": @(self.bufSlider.integerValue),
              @"RecMargin": @(self.marginStepper.integerValue),
              @"RecTiming": @(self.timingStepper.integerValue),
              @"PassThruLeft": @(self.thruL.state == NSControlStateValueOn),
              @"PassThruRight": @(self.thruR.state == NSControlStateValueOn),
              @"LowLatency": @(self.lowLatency.state == NSControlStateValueOn) };
}
- (void)reload {
    self.dev = FindUA25();
    NSDictionary* d = ReadSettings(self.dev);
    if (!d) {
        self.dev = kAudioObjectUnknown;
        self.status.stringValue = @"UA-25: not connected";
        // Roland's wording (Localizable.strings "TheDeviceIsNotFound")
        self.note.stringValue = @"The device could not be found. Connect the UA-25 with its ADVANCE switch on; the settings stored in the driver become effective when it is connected.";
        [self setControlsEnabled:NO];
        self.stats.stringValue = @"";
        self.dirty = NO;
        return;
    }
    [self setControlsEnabled:YES];
    self.applied = d;
    if (!self.dirty) [self showSettings:d];
    [self updateStatus:d];
}
- (void)updateStatus:(NSDictionary*)d {
    int rate = IntOf(d, @"SampleRate");
    BOOL running = IntOf(d, @"Running");
    NSString* r = rate % 1000 ? [NSString stringWithFormat:@"%.1fkHz", rate / 1000.0] : [NSString stringWithFormat:@"%dkHz", rate / 1000];
    double outMs = (IntOf(d, @"OutputSafetyOffset") + IntOf(d, @"OutputLatency")) * 1000.0 / std::max(rate, 1);
    double inMs = (IntOf(d, @"InputSafetyOffset") + IntOf(d, @"InputLatency")) * 1000.0 / std::max(rate, 1);
    self.status.stringValue = [NSString stringWithFormat:@"UA-25 %@ — %@   ·   driver latency out %.1f ms / in %.1f ms (+ your app's buffer)",
                               r, running ? @"running" : @"idle", outMs, inMs];
    if (running) {
        int late = IntOf(d, @"OutputLateReads"), inLate = IntOf(d, @"InputLateReads");
        NSMutableString* s = [NSMutableString stringWithFormat:@"stream: errors in %d / out %d · resyncs %d · skipped %d fr · late ring out %d / in %d",
                              IntOf(d, @"InErrors"), IntOf(d, @"OutErrors"), IntOf(d, @"Resyncs"), IntOf(d, @"SkippedFrames"), late, inLate];
        [s appendFormat:@"\nfeeder: real-time %@ · worst USB enqueue %d µs · worst slack %d ms",
                        IntOf(d, @"RTThread") ? @"yes" : @"NO", IntOf(d, @"MaxEnqueueUs"), IntOf(d, @"MinOutSlackMs")];
        if (IntOf(d, @"LowLatencyActive")) [s appendFormat:@" · late-fill misses %d", IntOf(d, @"FillMisses")];
        self.stats.stringValue = s;
        if (!self.dirty)
            self.note.stringValue = (late || inLate || IntOf(d, @"Resyncs"))
                ? @"Dropouts detected. If you hear clicks, increase the Audio Buffer Size (or turn off low latency mode)."
                : @"";
    } else {
        self.stats.stringValue = @"stream: idle (counters appear while an app is using the UA-25)";
        if (!self.dirty) self.note.stringValue = @"";
    }
}

// --- actions ---------------------------------------------------------------
- (void)changed:(id)sender { [self syncLabels]; self.dirty = YES; self.note.stringValue = @"Click Apply to use the new settings."; }
- (void)stepped:(id)sender { [self changed:sender]; }
- (void)fieldChanged:(NSTextField*)f {
    if (f == self.marginField) self.marginStepper.integerValue = std::min(std::max((int)f.integerValue, ua25::kRecMarginMin), ua25::kRecMarginMax);
    else self.timingStepper.integerValue = std::min(std::max((int)f.integerValue, ua25::kRecTimingMin), ua25::kRecTimingMax);
    [self changed:f];
}
- (void)doDefault:(id)sender {
    self.bufSlider.integerValue = ua25::kDefaultBufferIndex;
    self.marginStepper.integerValue = ua25::kDefaultRecMargin;
    self.timingStepper.integerValue = ua25::kDefaultRecTiming;
    self.lowLatency.state = NSControlStateValueOff;
    [self changed:sender];
}
- (void)doRevert:(id)sender {
    self.dirty = NO;
    if (self.applied) [self showSettings:self.applied];
    self.note.stringValue = @"";
}
- (BOOL)apply {
    if (self.dev == kAudioObjectUnknown) return NO;
    OSStatus s = WriteSettings(self.dev, [self currentChanges]);
    if (s != noErr) {
        NSAlert* a = [NSAlert new];
        a.messageText = @"Could not apply the settings";
        a.informativeText = [NSString stringWithFormat:@"The driver returned error %d.", (int)s];
        [a runModal];
        return NO;
    }
    self.dirty = NO;
    self.note.stringValue = @"Settings applied. Audio restarts briefly if buffer, margin, timing or mode changed.";
    [self reload];
    return YES;
}
- (void)doApply:(id)sender { [self apply]; }
- (void)tick:(NSTimer*)t {
    AudioObjectID d = FindUA25();
    if (d != self.dev || d == kAudioObjectUnknown) { [self reload]; return; }
    NSDictionary* s = ReadSettings(d);
    if (s) { self.applied = s; [self updateStatus:s]; }
}

// --- closing with unapplied changes (Roland: "Apply configuration changes?") ---
- (BOOL)windowShouldClose:(NSWindow*)w {
    if (!self.dirty || self.dev == kAudioObjectUnknown) return YES;
    NSAlert* a = [NSAlert new];
    a.messageText = @"Apply configuration changes?";
    [a addButtonWithTitle:@"Apply"];
    [a addButtonWithTitle:@"Cancel"];
    [a addButtonWithTitle:@"Don't Apply"];
    NSModalResponse r = [a runModal];
    if (r == NSAlertFirstButtonReturn) return [self apply];
    if (r == NSAlertSecondButtonReturn) return NO;
    return YES;
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)app { return YES; }
@end

int main(int argc, const char* argv[]) {
    @autoreleasepool {
        NSApplication* app = [NSApplication sharedApplication];
        app.activationPolicy = NSApplicationActivationPolicyRegular;
        // minimal menu so Cmd-Q / Cmd-W work
        NSMenu* bar = [NSMenu new];
        NSMenuItem* appItem = [NSMenuItem new];
        [bar addItem:appItem];
        NSMenu* m = [NSMenu new];
        [m addItemWithTitle:@"Close Window" action:@selector(performClose:) keyEquivalent:@"w"];
        [m addItemWithTitle:@"Quit UA-25 Driver Settings" action:@selector(terminate:) keyEquivalent:@"q"];
        appItem.submenu = m;
        app.mainMenu = bar;
        SettingsController* c = [SettingsController new];
        app.delegate = c;
        [app run];
    }
    return 0;
}
