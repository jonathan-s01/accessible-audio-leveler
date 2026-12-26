// Level Rider window. Every control works with VoiceOver, the keyboard and the mouse.
#import <Cocoa/Cocoa.h>
#import <AudioUnit/AUCocoaUIView.h>
#include <algorithm>
#include <cmath>
#import <CoreMIDI/CoreMIDI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include "Params.h"

// ---- Moving Logic's playhead ----
// Plug-ins cannot move the playhead themselves. Logic does follow MIDI Machine Control "locate"
// messages when "Listen to MIDI Machine Control (MMC) Input" is on in its project settings.
static MIDIEndpointRef LRMidiSource() {
    static MIDIEndpointRef source = 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        MIDIClientRef client = 0;
        if (MIDIClientCreateWithBlock(CFSTR("Level Rider"), &client, nullptr) == noErr)
            MIDISourceCreate(client, CFSTR("Level Rider"), &source);
    });
    return source;
}
static void LRLocate(double seconds) {
    MIDIEndpointRef src = LRMidiSource();
    if (!src) return;
    double t = 3600 + std::max(0.0, seconds);   // Logic projects start at one hour by default
    int whole = int(t), frame = int((t - whole) * 25);
    Byte m[] = {0xF0, 0x7F, 0x7F, 0x06, 0x44, 0x06, 0x01, Byte(0x20 | (whole / 3600 % 24)),   // 0x20: 25 frames a second
                Byte(whole / 60 % 60), Byte(whole % 60), Byte(frame), 0, 0xF7};
    MIDIPacketList list;
    MIDIPacket* p = MIDIPacketListInit(&list);
    if (MIDIPacketListAdd(&list, sizeof(list), p, 0, sizeof(m), m)) MIDIReceived(src, &list);
}

static NSString* LRFormat(int p, float v) {
    switch (kParams[p].unit) {
    case kAudioUnitParameterUnit_Decibels: {
        if (std::fabs(v) < 0.05f) return @"0.0 dB";
        BOOL sign = p == kOutput || p == kCurrentRide || p == kRideLevel;
        return [NSString stringWithFormat:sign ? @"%+.1f dB" : @"%.1f dB", v]; }
    case kAudioUnitParameterUnit_Milliseconds: return [NSString stringWithFormat:@"%.0f ms", v];
    case kAudioUnitParameterUnit_Percent: return [NSString stringWithFormat:@"%.0f percent", v];
    default: return [NSString stringWithFormat:@"%g", v];
    }
}

// ---- Slider ----
@interface LevelRiderSlider : NSView
@property int param;
@property (nonatomic) float value;
@property (copy) void (^onChange)(float);
@property (copy) void (^onGesture)(BOOL begin);
@end

@implementation LevelRiderSlider
- (instancetype)initWithParam:(int)p {
    if ((self = [super initWithFrame:NSZeroRect])) {
        _param = p; _value = kParams[p].def;
        self.toolTip = @(kParams[p].help);
        self.focusRingType = NSFocusRingTypeExterior;
    }
    return self;
}
- (NSSize)intrinsicContentSize { return NSMakeSize(260, 26); }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)canBecomeKeyView { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent*)e { return YES; }
- (void)setValue:(float)v { if (v != _value) { _value = v; self.needsDisplay = YES; } }
- (NSRect)focusRingMaskBounds { return self.bounds; }
- (void)drawFocusRingMask { [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:6 yRadius:6] fill]; }
- (void)drawRect:(NSRect)r {
    const ParamDef& d = kParams[_param];
    NSRect b = NSInsetRect(self.bounds, 12, 0);
    CGFloat y = NSMidY(b), x = b.origin.x + b.size.width * (_value - d.min) / (d.max - d.min);
    NSRect track = NSMakeRect(b.origin.x, y - 3, b.size.width, 6);
    [NSColor.tertiaryLabelColor setFill];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:3 yRadius:3] fill];
    track.size.width = x - b.origin.x;
    [NSColor.controlAccentColor setFill];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:3 yRadius:3] fill];
    NSBezierPath* knob = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x - 9, y - 9, 18, 18)];
    [NSColor.labelColor setFill]; [knob fill];
    [NSColor.windowBackgroundColor setStroke]; knob.lineWidth = 2; [knob stroke];
}
// Changes the value and tells the plug-in.
- (void)apply:(float)v {
    const ParamDef& d = kParams[_param];
    self.value = std::clamp(v, d.min, d.max);
    if (self.onChange) self.onChange(_value);
    NSAccessibilityPostNotification(self, NSAccessibilityValueChangedNotification);
}
- (void)applyOnce:(float)v {
    if (self.onGesture) self.onGesture(YES);
    [self apply:v];
    if (self.onGesture) self.onGesture(NO);
}
- (void)stepBy:(float)steps {
    float s = kParams[_param].step;
    [self applyOnce:std::round((_value + steps * s) / s) * s];
}
- (void)dragTo:(NSEvent*)e {
    const ParamDef& d = kParams[_param];
    NSRect b = NSInsetRect(self.bounds, 12, 0);
    float f = ([self convertPoint:e.locationInWindow fromView:nil].x - b.origin.x) / b.size.width;
    float v = d.min + std::clamp(f, 0.f, 1.f) * (d.max - d.min);
    [self apply:std::round(v / d.step) * d.step];
}
- (void)mouseDown:(NSEvent*)e {
    [self.window makeFirstResponder:self];
    if (e.clickCount == 2) { [self typeValue]; return; }
    if (self.onGesture) self.onGesture(YES);
    [self dragTo:e];
    while ((e = [self.window nextEventMatchingMask:NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp]).type != NSEventTypeLeftMouseUp)
        [self dragTo:e];
    if (self.onGesture) self.onGesture(NO);
}
- (void)keyDown:(NSEvent*)e {
    NSString* c = e.charactersIgnoringModifiers;
    unichar k = c.length ? [c characterAtIndex:0] : 0;
    if (!(e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption))) {
        switch (k) {
        case NSUpArrowFunctionKey: case NSRightArrowFunctionKey: [self stepBy:1]; return;
        case NSDownArrowFunctionKey: case NSLeftArrowFunctionKey: [self stepBy:-1]; return;
        case NSPageUpFunctionKey: [self stepBy:6]; return;
        case NSPageDownFunctionKey: [self stepBy:-6]; return;
        case NSHomeFunctionKey: [self applyOnce:kParams[_param].min]; return;
        case NSEndFunctionKey: [self applyOnce:kParams[_param].max]; return;
        case '\r': case 3: [self typeValue]; return;
        }
    }
    [super keyDown:e];   // everything else, such as Space, goes to the host
}
- (BOOL)typeValue {
    const ParamDef& d = kParams[_param];
    NSAlert* a = [NSAlert new];
    a.messageText = [NSString stringWithFormat:@"Type a value for %s", d.name];
    a.informativeText = [NSString stringWithFormat:@"From %@ to %@.", LRFormat(_param, d.min), LRFormat(_param, d.max)];
    [a addButtonWithTitle:@"OK"];
    [a addButtonWithTitle:@"Cancel"];
    NSTextField* f = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 200, 24)];
    f.stringValue = [NSString stringWithFormat:@"%.4g", _value];
    f.accessibilityLabel = @(d.name);
    a.accessoryView = f;
    a.window.initialFirstResponder = f;
    if ([a runModal] == NSAlertFirstButtonReturn) {
        NSString* t = [f.stringValue stringByReplacingOccurrencesOfString:@"\u2212" withString:@"-"];
        double v;
        if ([[NSScanner scannerWithString:t] scanDouble:&v]) [self applyOnce:float(v)]; else NSBeep();
    }
    return YES;
}
- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilitySliderRole; }
- (NSString*)accessibilityLabel { return @(kParams[_param].name); }
- (NSString*)accessibilityHelp { return @(kParams[_param].help); }
- (id)accessibilityValue { return @(_value); }
- (void)setAccessibilityValue:(id)v { if ([v respondsToSelector:@selector(floatValue)]) [self applyOnce:[v floatValue]]; }
- (NSString*)accessibilityValueDescription { return LRFormat(_param, _value); }
- (id)accessibilityMinValue { return @(kParams[_param].min); }
- (id)accessibilityMaxValue { return @(kParams[_param].max); }
- (NSAccessibilityOrientation)accessibilityOrientation { return NSAccessibilityOrientationHorizontal; }
- (BOOL)isAccessibilityEnabled { return YES; }
- (BOOL)accessibilityPerformIncrement { [self stepBy:1]; return YES; }
- (BOOL)accessibilityPerformDecrement { [self stepBy:-1]; return YES; }
- (NSArray<NSAccessibilityCustomAction*>*)accessibilityCustomActions {
    return @[[[NSAccessibilityCustomAction alloc] initWithName:@"Type a value" target:self selector:@selector(typeValue)]];
}
@end

// ---- Status: a picture of the ride, and one line of text for VoiceOver ----
@interface LevelRiderStatus : NSView
@property float level, ride;
@property BOOL writing;
@property int mode;
@property BOOL learning, ahead, mismatched;
@end
@implementation LevelRiderStatus
- (NSSize)intrinsicContentSize { return NSMakeSize(NSViewNoIntrinsicMetric, 64); }
- (NSString*)text {
    NSString* state = self.learning ? @"Learning target" : self.writing ? @"Writing automation"
        : self.mode == kModeWrite ? @"Ready to write, press play" : self.mode == kModeFollow ? @"Following automation" : @"Riding live";
    NSString* lev = self.level < -70 ? @"no vocal" : [@"vocal " stringByAppendingString:LRFormat(kVocalLevel, self.level)];
    if (self.ahead && !self.learning) state = [state stringByAppendingString:@", looking ahead"];
    else if (self.mismatched && !self.learning) state = [state stringByAppendingString:@", audio does not match"];
    return [NSString stringWithFormat:@"%@, %@, ride %@", state, lev, LRFormat(kCurrentRide, self.ride)];
}
- (void)drawRect:(NSRect)r {
    NSRect b = self.bounds;
    [self.text drawAtPoint:NSMakePoint(0, 34) withAttributes:@{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:15 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: NSColor.labelColor}];
    NSRect bar = NSMakeRect(0, 6, b.size.width, 16);
    [NSColor.quaternaryLabelColor setFill]; NSRectFillUsingOperation(bar, NSCompositingOperationSourceOver);
    CGFloat mid = NSMidX(bar), w = mid * std::clamp(self.ride / 12.f, -1.f, 1.f);
    [NSColor.controlAccentColor setFill];
    NSRectFill(NSMakeRect(std::min(mid, mid + w), 6, std::fabs(w), 16));
    [NSColor.labelColor setFill]; NSRectFill(NSMakeRect(mid - 1, 2, 2, 24));
}
- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityStaticTextRole; }
- (NSString*)accessibilityLabel { return @"Status"; }
- (id)accessibilityValue { return self.text; }
@end

// ---- Window ----
@interface LevelRiderView : NSView
@end
@implementation LevelRiderView {
    AudioUnit _au;
    NSTimer* _timer;
    NSMutableArray<LevelRiderSlider*>* _sliders;
    NSMutableDictionary<NSNumber*, NSTextField*>* _values;
    NSPopUpButton *_mode, *_pauses;
    NSButton *_learn, *_analyze, *_high, *_low;
    NSTextField* _place;
    AnalyzeState _analysis;
    LevelRiderStatus* _status;
    BOOL _started;
}
- (float)get:(int)p { float v = kParams[p].def; if (_au) AudioUnitGetParameter(_au, p, kAudioUnitScope_Global, 0, &v); return v; }
- (void)gesture:(int)p begin:(BOOL)b {
    AudioUnitEvent e = {};
    e.mEventType = b ? kAudioUnitEvent_BeginParameterChangeGesture : kAudioUnitEvent_EndParameterChangeGesture;
    e.mArgument.mParameter = {_au, (AudioUnitParameterID)p, kAudioUnitScope_Global, 0};
    AUEventListenerNotify(nullptr, nullptr, &e);
}
- (void)set:(int)p to:(float)v {
    AudioUnitParameter q = {_au, (AudioUnitParameterID)p, kAudioUnitScope_Global, 0};
    AUParameterSet(nullptr, nullptr, &q, v, 0);
}
- (void)setOnce:(int)p to:(float)v { [self gesture:p begin:YES]; [self set:p to:v]; [self gesture:p begin:NO]; }

- (NSTextField*)text:(NSString*)s {
    NSTextField* t = [NSTextField labelWithString:s];
    t.font = [NSFont systemFontOfSize:15];
    // The control itself speaks its name and value. AppKit exposes the cell, so hide both.
    t.accessibilityElement = NO; t.cell.accessibilityElement = NO;
    return t;
}
- (NSButton*)button:(NSString*)title action:(SEL)a help:(NSString*)help {
    NSButton* b = [NSButton buttonWithTitle:title target:self action:a];
    b.font = [NSFont systemFontOfSize:15];
    b.accessibilityHelp = b.cell.accessibilityHelp = b.toolTip = help;
    return b;
}
- (NSPopUpButton*)popup:(int)p {
    NSPopUpButton* b = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [b addItemsWithTitles:[@(kParams[p].choices) componentsSeparatedByString:@"|"]];
    b.font = [NSFont systemFontOfSize:15];
    b.tag = p; b.target = self; b.action = @selector(picked:);
    b.accessibilityLabel = @(kParams[p].name);
    b.cell.accessibilityLabel = @(kParams[p].name);
    b.accessibilityHelp = b.cell.accessibilityHelp = b.toolTip = @(kParams[p].help);
    return b;
}
- (instancetype)initWithAU:(AudioUnit)au {
    if (!(self = [super initWithFrame:NSMakeRect(0, 0, 580, 520)])) return nil;
    _au = au; _sliders = [NSMutableArray array]; _values = [NSMutableDictionary dictionary];
    _status = [LevelRiderStatus new];
    _mode = [self popup:kMode];
    _pauses = [self popup:kPauses];
    _learn = [self button:@"Learn Target" action:@selector(learn:) help:@"Press this, play the vocal, then stop. Target is set to the average level."];

    _high = [self button:@"Go to Highest" action:@selector(jump:) help:@"Goes to the loudest part played so far."];
    _low = [self button:@"Go to Lowest" action:@selector(jump:) help:@"Goes to the quietest part above Lowest Floor."];
    _low.tag = 1;
    _place = [NSTextField wrappingLabelWithString:@"Analyze a file, or play the track once, to look ahead and to find the highest and lowest parts."];
    _place.font = [NSFont systemFontOfSize:15]; _place.selectable = NO;
    _place.accessibilityLabel = @"Result"; _place.cell.accessibilityLabel = @"Result";
    _analyze = [self button:@"Analyze File" action:@selector(analyze:) help:@"Reads the vocal from an audio file, so you do not have to play it through."];
    LRMidiSource();

    NSGridView* g = [NSGridView gridViewWithNumberOfColumns:3 rows:0];
    g.rowSpacing = 10; g.columnSpacing = 12;
    NSView* none = NSGridCell.emptyContentView;
    [g addRowWithViews:@[[self text:@"Mode"], _mode, none]];
    __weak LevelRiderView* weak = self;
    for (int p : {kTarget, kMaxBoost, kMaxCut, kAttack, kRelease, kLookAhead, kIgnoreBelow, kMusic, kOutput, kFloor}) {
        LevelRiderSlider* s = [[LevelRiderSlider alloc] initWithParam:p];
        s.onChange = ^(float v) { [weak set:p to:v]; [weak refresh]; };
        s.onGesture = ^(BOOL b) { [weak gesture:p begin:b]; };
        NSTextField* v = [self text:@""];
        v.font = [NSFont monospacedDigitSystemFontOfSize:15 weight:NSFontWeightRegular];
        [_sliders addObject:s]; _values[@(p)] = v;
        [g addRowWithViews:@[[self text:@(kParams[p].name)], s, v]];
        if (p == kTarget) [g addRowWithViews:@[none, _learn, none]];
        if (p == kTarget) [g addRowWithViews:@[none, _analyze, none]];
        if (p == kFloor) { [g addRowWithViews:@[none, _high, none]]; [g addRowWithViews:@[none, _low, none]]; }
        if (p == kIgnoreBelow) [g addRowWithViews:@[[self text:@(kParams[kPauses].name)], _pauses, none]];
    }
    [g columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
    [g columnAtIndex:1].width = 290;
    [g columnAtIndex:1].xPlacement = NSGridCellPlacementFill;
    [g columnAtIndex:2].width = 95;
    for (NSInteger i = 0; i < g.numberOfRows; ++i) [g rowAtIndex:i].yPlacement = NSGridCellPlacementCenter;

    NSStackView* st = [NSStackView stackViewWithViews:@[_status, g, _place]];
    st.orientation = NSUserInterfaceLayoutOrientationVertical;
    st.alignment = NSLayoutAttributeLeading; st.spacing = 14;
    st.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:st];
    [NSLayoutConstraint activateConstraints:@[
        [st.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:20],
        [st.topAnchor constraintEqualToAnchor:self.topAnchor constant:16],
        [_status.widthAnchor constraintEqualToConstant:540],
        [_place.widthAnchor constraintEqualToConstant:540], [_place.heightAnchor constraintEqualToConstant:40]]];

    // Tab order matches reading order.
    NSArray<NSView*>* order = @[_mode, _sliders[0], _learn, _analyze, _sliders[1], _sliders[2], _sliders[3], _sliders[4], _sliders[5], _sliders[6], _pauses, _sliders[7], _sliders[8], _sliders[9], _high, _low];
    for (NSUInteger i = 0; i + 1 < order.count; ++i) order[i].nextKeyView = order[i + 1];
    order.lastObject.nextKeyView = order[0];
    [self layoutSubtreeIfNeeded];
    [self setFrameSize:NSMakeSize(580, std::ceil(st.frame.size.height) + 34)];
    [self refresh];
    return self;
}
- (void)drawRect:(NSRect)r { [NSColor.windowBackgroundColor setFill]; NSRectFill(r); }
- (void)viewDidMoveToWindow {
    [_timer invalidate]; _timer = nil;
    if (!self.window) return;
    __weak LevelRiderView* weak = self;
    _timer = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer* t) { [weak refresh]; }];
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
}
- (void)dealloc { [_timer invalidate]; }
- (void)say:(NSString*)s {
    if (!self.window) return;
    NSAccessibilityPostNotificationWithUserInfo(NSApp.mainWindow ?: self.window, NSAccessibilityAnnouncementRequestedNotification,
        @{NSAccessibilityAnnouncementKey: s, NSAccessibilityPriorityKey: @(NSAccessibilityPriorityHigh)});
}
- (void)picked:(NSPopUpButton*)b { [self setOnce:int(b.tag) to:b.indexOfSelectedItem]; [self refresh]; }
- (void)learn:(id)s {
    BOOL on = [self get:kLearn] < 0.5f;
    [self setOnce:kLearn to:on];
    if (on) [self say:@"Learning. Play the vocal, then stop."];
    [self refresh];
}
- (NSString*)time:(double)t {
    int min = int(t / 60);
    return min ? [NSString stringWithFormat:@"%d min %.1f sec", min, t - min * 60] : [NSString stringWithFormat:@"%.1f sec", t];
}
- (AnalyzeStatus)analysis {
    AnalyzeStatus a = {}; UInt32 size = sizeof(a);
    AudioUnitGetProperty(_au, kPropAnalyze, kAudioUnitScope_Global, 0, &a, &size);
    return a;
}
- (void)request:(NSURL*)url start:(double)start replace:(BOOL)all target:(BOOL)target {
    AnalyzeRequest r = {(__bridge CFURLRef)url, start, UInt32(all), UInt32(target)};
    AudioUnitSetProperty(_au, kPropAnalyze, kAudioUnitScope_Global, 0, &r, sizeof(r));
}
- (void)analyze:(id)sender {
    if ([self analysis].state == kAnalyzeRunning) { [self request:nil start:0 replace:NO target:NO]; [self refresh]; return; }
    ScanInfo scan = {}; UInt32 size = sizeof(scan); scan.position = -1;
    AudioUnitGetProperty(_au, kPropScan, kAudioUnitScope_Global, 0, &scan, &size);

    NSTextField* label = [self text:@"File starts at"];
    NSPopUpButton* where = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [where addItemWithTitle:@"Start of project"];
    if (scan.position >= 0) [where addItemWithTitle:[NSString stringWithFormat:@"Playhead, %@", [self time:scan.position]]];
    where.accessibilityLabel = @"File starts at"; where.cell.accessibilityLabel = @"File starts at";
    NSButton* target = [NSButton checkboxWithTitle:@"Set Target to the file's average level" target:nil action:nil];
    target.state = NSControlStateValueOn;
    NSStackView* row = [NSStackView stackViewWithViews:@[label, where, target]];
    row.edgeInsets = NSEdgeInsetsMake(10, 16, 10, 16); row.spacing = 12;
    [row setFrameSize:row.fittingSize];

    NSOpenPanel* p = [NSOpenPanel openPanel];
    p.title = @"Analyze File"; p.prompt = @"Analyze";
    p.message = @"Choose the vocal as an audio file, without Level Rider applied.";
    p.allowedContentTypes = @[UTTypeAudio];
    p.accessoryView = row; p.accessoryViewDisclosed = YES;
    if ([p runModal] != NSModalResponseOK || !p.URL) return;
    BOOL atPlayhead = where.indexOfSelectedItem == 1;
    [self request:p.URL start:atPlayhead ? scan.position : 0 replace:!atPlayhead target:target.state == NSControlStateValueOn];
    [self refresh];
}
- (void)showAnalysis {
    AnalyzeStatus a = [self analysis];
    if (a.state == kAnalyzeRunning) {
        NSString* s = [NSString stringWithFormat:@"Analyzing, %d percent", int(a.progress * 100)];
        if (![_place.stringValue isEqualToString:s]) _place.stringValue = s;
    }
    if (a.state == _analysis) return;
    BOOL first = !_started;
    _analysis = AnalyzeState(a.state);
    _analyze.title = a.state == kAnalyzeRunning ? @"Stop Analyzing" : @"Analyze File";
    if (first) return;
    NSString* s = a.state == kAnalyzeDone ? [NSString stringWithFormat:@"Analyzed %@. Target is %@.", [self time:a.seconds], LRFormat(kTarget, [self get:kTarget])]
        : a.state == kAnalyzeFailed ? @"That file could not be read." : a.state == kAnalyzeStopped ? @"Stopped. Nothing was changed." : nil;
    if (s) { _place.stringValue = s; [self say:s]; }
}
- (void)jump:(NSButton*)b {
    Place p = {}; UInt32 size = sizeof(p);
    OSStatus e = AudioUnitGetProperty(_au, kPropFind, kAudioUnitScope_Global, AudioUnitElement(b.tag), &p, &size);
    NSString* s;
    if (e || !p.found) {
        ScanInfo i = {}; size = sizeof(i);
        AudioUnitGetProperty(_au, kPropScan, kAudioUnitScope_Global, 0, &i, &size);
        s = b.tag && i.seconds > 0 ? @"Nothing found above Lowest Floor. Try a lower value." : @"Analyze a file or play the track first, so its levels are known.";
    } else {
        LRLocate(p.seconds);
        NSString* bar = @"";
        if (p.beat >= 0) bar = [NSString stringWithFormat:@"bar %d beat %d, ", int(p.beat / p.beatsPerBar) + 1, int(std::fmod(p.beat, p.beatsPerBar)) + 1];
        NSString* when = [self time:p.seconds];
        s = [NSString stringWithFormat:@"%@, %@, %@%@", b.tag ? @"Lowest" : @"Highest", LRFormat(kVocalLevel, p.db), bar, when];
    }
    _place.stringValue = s;
    [self say:s];
}
- (void)refresh {
    for (LevelRiderSlider* s in _sliders) {
        s.value = [self get:s.param];
        NSString* t = LRFormat(s.param, s.value);
        NSTextField* f = _values[@(s.param)];
        if (![f.stringValue isEqualToString:t]) f.stringValue = t;
    }
    int m = int([self get:kMode]), p = int([self get:kPauses]);
    if (_mode.indexOfSelectedItem != m) [_mode selectItemAtIndex:m];
    if (_pauses.indexOfSelectedItem != p) [_pauses selectItemAtIndex:p];

    BOOL learning = [self get:kLearn] > 0.5f;
    UInt32 writing = 0, size = sizeof(writing);
    AudioUnitGetProperty(_au, kPropWriting, kAudioUnitScope_Global, 0, &writing, &size);
    if (_started && learning != _status.learning) {
        _learn.title = learning ? @"Finish Learning" : @"Learn Target";
        if (!learning) {   // the plug-in sets Target a moment after learning ends
            __weak LevelRiderView* weak = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                if (weak) [weak say:[@"Target is " stringByAppendingString:LRFormat(kTarget, [weak get:kTarget])]]; });
        }
    }
    if (_started && BOOL(writing) != _status.writing) [self say:writing ? @"Writing automation" : @"Stopped writing"];
    if (!_started && learning) _learn.title = @"Finish Learning";
    ScanInfo scan = {}; size = sizeof(scan);
    AudioUnitGetProperty(_au, kPropScan, kAudioUnitScope_Global, 0, &scan, &size);
    [self showAnalysis];
    _status.ahead = scan.lookingAhead; _status.mismatched = scan.mismatched;
    _status.learning = learning; _status.writing = writing; _status.mode = m;
    _status.level = [self get:kVocalLevel]; _status.ride = [self get:kCurrentRide];
    _status.needsDisplay = YES;
    _started = YES;
}
@end

@interface LevelRiderViewFactory : NSObject <AUCocoaUIBase>
@end
@implementation LevelRiderViewFactory
- (unsigned)interfaceVersion { return 0; }
- (NSString*)description { return @"Level Rider"; }
- (NSView*)uiViewForAudioUnit:(AudioUnit)au withSize:(NSSize)size { return [[LevelRiderView alloc] initWithAU:au]; }
@end
