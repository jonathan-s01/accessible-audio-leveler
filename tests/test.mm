// Tests Level Rider by acting as a small host. It does not need Logic, or the plug-in installed.
#import <Cocoa/Cocoa.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AudioUnit/AUCocoaUIView.h>
#import <CoreMIDI/CoreMIDI.h>
#include <vector>
#include "../src/Params.h"

static int fails = 0;
#define CHECK(c, ...) do { bool ok = (c); printf("%s: ", ok ? "pass" : "FAIL"); printf(__VA_ARGS__); puts(""); if (!ok) fails++; } while (0)
static const double FS = 48000; static const UInt32 N = 512;
static bool gPlaying = false;
static double gPos = 0;
static float (*gLevel)(double) = nullptr;      // dB for a time in seconds
static float (*gMusic)(double) = nullptr;

static OSStatus transport(void*, Boolean* p, Boolean* r, Boolean* c, Float64* s, Boolean* cy, Float64* a, Float64* b) {
    if (p) *p = gPlaying; if (r) *r = false; if (c) *c = false; if (s) *s = gPos; if (cy) *cy = false; if (a) *a = 0; if (b) *b = 0; return noErr; }
static OSStatus input(void* u, AudioUnitRenderActionFlags*, const AudioTimeStamp*, UInt32, UInt32 n, AudioBufferList* l) {
    auto f = u ? gMusic : gLevel;
    for (UInt32 i = 0; i < n; ++i) {
        double t = (gPos + i) / FS; float db = f(t);
        float v = db <= -120 ? 0 : float(std::pow(10, db / 20) * std::sqrt(2.) * std::sin(2 * M_PI * 1000 * t));
        for (UInt32 c = 0; c < l->mNumberBuffers; ++c) ((float*)l->mBuffers[c].mData)[i] = v;
    }
    return noErr; }

static OSStatus beat(void*, Float64* b, Float64* t) { if (b) *b = gPos / FS * 2; if (t) *t = 120; return noErr; }   // 120 bpm
static std::vector<Byte> midi;
struct AutoPoint { double t; float v; };
static std::vector<AutoPoint> points; static int begins = 0, ends = 0; static bool outside = false;
static void onEvent(void*, void*, const AudioUnitEvent* e, UInt64, Float32 v) {
    if (e->mEventType == kAudioUnitEvent_BeginParameterChangeGesture) begins++;
    else if (e->mEventType == kAudioUnitEvent_EndParameterChangeGesture) ends++;
    else { if (begins == ends) outside = true; points.push_back({gPos / FS, v}); }
}

// Writes a 1 kHz tone whose level follows level(t), as a 16-bit mono WAV.
static NSURL* writeFile(NSString* name, double secs, double fs, float (*level)(double)) {
    NSURL* u = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    AudioStreamBasicDescription d = {}; d.mSampleRate = fs; d.mFormatID = kAudioFormatLinearPCM;
    d.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    d.mBitsPerChannel = 16; d.mChannelsPerFrame = 1; d.mFramesPerPacket = 1; d.mBytesPerFrame = d.mBytesPerPacket = 2;
    ExtAudioFileRef f; ExtAudioFileCreateWithURL((__bridge CFURLRef)u, kAudioFileWAVEType, &d, nullptr, kAudioFileFlags_EraseFile, &f);
    int n = int(fs / 10); std::vector<float> tone(n); std::vector<SInt16> b(n);
    for (int i = 0; i < n; ++i) tone[i] = std::sqrt(2.) * std::sin(2 * M_PI * 1000 * i / fs);
    for (int k = 0; k < int(secs * 10); ++k) {
        float db = level(k / 10.0), g = db <= -120 ? 0 : std::pow(10, db / 20) * 32767;
        for (int i = 0; i < n; ++i) b[i] = SInt16(std::lround(tone[i] * g));
        AudioBufferList l; l.mNumberBuffers = 1; l.mBuffers[0] = {1, UInt32(n * 2), b.data()};
        ExtAudioFileWrite(f, n, &l);
    }
    ExtAudioFileDispose(f); return u;
}
static AudioUnit au;
static void set(int p, float v) { AudioUnitSetParameter(au, p, kAudioUnitScope_Global, 0, v, 0); }
static float get(int p) { float v = 0; AudioUnitGetParameter(au, p, kAudioUnitScope_Global, 0, &v); return v; }
static void spin(double s) { CFRunLoopRunInMode(kCFRunLoopDefaultMode, s, false); }
// Plays, and returns output level (dB) in each 100 ms. follow: automation to play back.
static std::vector<float> play(double secs, bool live, const std::vector<AutoPoint>* follow = nullptr, float* peakJump = nullptr) {
    std::vector<float> L(N), Rr(N), out; double acc = 0; int cnt = 0; size_t k = 0;
    gPlaying = true; gPos = 0; CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    while (gPos < secs * FS) {
        if (follow) while (k < follow->size() && (*follow)[k].t <= gPos / FS) set(kRideLevel, (*follow)[k++].v);
        struct { AudioBufferList l; AudioBuffer x; } b; b.l.mNumberBuffers = 2;
        b.l.mBuffers[0] = {1, N * 4, L.data()}; b.l.mBuffers[1] = {1, N * 4, Rr.data()};
        AudioTimeStamp ts = {}; ts.mFlags = kAudioTimeStampSampleTimeValid; ts.mSampleTime = gPos;
        AudioUnitRenderActionFlags f = 0;
        OSStatus e = AudioUnitRender(au, &f, &ts, 0, N, &b.l);
        if (e) { CHECK(false, "render error %d", (int)e); break; }
        for (UInt32 i = 0; i < N; ++i) {
            acc += L[i] * L[i];
            if (++cnt == 4800) { out.push_back(10 * std::log10(acc / cnt + 1e-12)); acc = 0; cnt = 0; } }
        gPos += N;
        if (live) { double ahead = gPos / FS - (CFAbsoluteTimeGetCurrent() - t0); if (ahead > 0) spin(ahead); }
    }
    return out;
}
static void stop() { gPlaying = false; spin(0.8); }
static float steps(double t) { return t < 2 ? -20 : t < 4 ? -26 : t < 6 ? -16 : t < 7 ? -120 : -20; }

int main(int argc, char** argv) { @autoreleasepool {
    [NSApplication sharedApplication];
    CFURLRef url = (__bridge CFURLRef)[NSURL fileURLWithPath:@(argv[1])];
    CFBundleRef bundle = CFBundleCreate(nullptr, url);
    auto factory = (AudioComponentFactoryFunction)CFBundleGetFunctionPointerForName(bundle, CFSTR("LevelRiderFactory"));
    CHECK(factory != nullptr, "plug-in loads"); if (!factory) return 1;
    AudioComponentDescription d = {'aufx', 'LvRd', 'JSie', 0, 0};
    AudioComponent comp = AudioComponentRegister(&d, CFSTR("Test: Level Rider"), 1, factory);
    CHECK(AudioComponentInstanceNew(comp, &au) == noErr, "plug-in opens");

    AudioStreamBasicDescription f; UInt32 sz = sizeof(f);
    AudioUnitGetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, &sz);
    f.mSampleRate = FS;
    for (int b : {0, 1}) AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, b, &f, sizeof(f));
    AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &f, sizeof(f));
    AURenderCallbackStruct cb = {input, nullptr};
    AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof(cb));
    HostCallbackInfo h = {}; h.transportStateProc2 = transport; h.beatAndTempoProc = beat;
    AudioUnitSetProperty(au, kAudioUnitProperty_HostCallbacks, kAudioUnitScope_Global, 0, &h, sizeof(h));
    CHECK(AudioUnitInitialize(au) == noErr, "plug-in initializes");

    AUEventListenerRef lis; AUEventListenerCreate(onEvent, nullptr, CFRunLoopGetMain(), kCFRunLoopDefaultMode, 0.001, 0.001, &lis);
    for (auto t : {kAudioUnitEvent_BeginParameterChangeGesture, kAudioUnitEvent_EndParameterChangeGesture, kAudioUnitEvent_ParameterValueChange}) {
        AudioUnitEvent e = {}; e.mEventType = t; e.mArgument.mParameter = {au, kRideLevel, kAudioUnitScope_Global, 0};
        AUEventListenerAddEventType(lis, nullptr, &e); }

    gLevel = steps; set(kAttack, 200); set(kRelease, 200); set(kLookAhead, 0);
    auto o = play(8, false);
    CHECK(std::fabs(o[18] + 20) < 0.7, "steady vocal stays at target (%.1f dB)", o[18]);
    CHECK(std::fabs(o[38] + 20) < 0.7, "quiet vocal is raised to target (%.1f dB)", o[38]);
    CHECK(std::fabs(o[58] + 20) < 0.7, "loud vocal is lowered to target (%.1f dB)", o[58]);
    CHECK(o[65] < -100, "silence stays silent");
    set(kMaxBoost, 2); o = play(4, false);
    CHECK(std::fabs(o[38] + 24) < 0.7, "Max Boost limits the ride (%.1f dB)", o[38]);
    set(kMaxBoost, 6);

    stop(); points.clear(); begins = ends = 0; outside = false;
    play(1, true); stop();
    CHECK(points.empty() && begins == 0, "Ride live sends no automation");

    set(kMode, kModeWrite); spin(0.3);
    CHECK(begins == 0, "Write waits for playback");
    auto live = play(8, true); stop();
    CHECK(begins == 1 && ends == 1 && !outside, "one automation pass per playback (%d begin, %d end)", begins, ends);
    float lo = 99, hi = -99; for (auto& p : points) { lo = std::min(lo, p.v); hi = std::max(hi, p.v); }
    CHECK(points.size() > 30 && hi > 5 && lo < -3, "automation has %zu points, from %.1f to %.1f dB", points.size(), lo, hi);

    auto recorded = points; set(kMode, kModeFollow); set(kTarget, -40);
    auto back = play(8, false, &recorded); double worst = 0;
    for (size_t i = 5; i < back.size(); ++i) if (live[i] > -60) worst = std::max(worst, (double)std::fabs(back[i] - live[i]));
    CHECK(worst < 1.5, "played back automation matches the live ride (largest difference %.2f dB)", worst);
    points.clear(); spin(0.2); CHECK(points.empty(), "Follow sends no automation");

    set(kMode, kModeRide); stop(); set(kLearn, 1);
    gLevel = [](double t) { return std::fmod(t, 1) < 0.6 ? -27.f : -120.f; };
    play(3, true); stop();
    CHECK(get(kLearn) == 0 && std::fabs(get(kTarget) + 27) <= 1, "Learn sets Target when playback stops (%.1f dB)", get(kTarget));

    cb.inputProcRefCon = &gMusic;
    AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 1, &cb, sizeof(cb));
    gLevel = [](double) { return -20.f; }; gMusic = [](double t) { return t < 6 ? -26.f : -20.f; };
    set(kTarget, -20); set(kMusic, 100); AudioUnitReset(au, kAudioUnitScope_Global, 0);
    o = play(8, false);
    CHECK(o[75] - o[55] > 2, "Follow Music raises the vocal with the music (%.1f dB)", o[75] - o[55]);

    // Attack and release. The level steps up 8 dB at 2 s and down 8 dB at 4 s.
    set(kMusic, 0); set(kIgnoreBelow, -45); set(kMaxBoost, 12); set(kMaxCut, 12);
    gLevel = [](double t) { return t < 2 || t >= 4 ? -24.f : -16.f; };
    auto fresh = [] { AudioUnitReset(au, kAudioUnitScope_Global, 0); };
    set(kAttack, 50); set(kRelease, 1500); fresh(); o = play(6, false);
    CHECK(o[23] < -19 && o[43] < -22, "fast attack, slow release (%.1f, %.1f dB after 0.3 s)", o[23], o[43]);
    set(kAttack, 1500); set(kRelease, 50); fresh(); o = play(6, false);
    CHECK(o[23] > -18 && o[43] > -22, "slow attack, fast release (%.1f, %.1f dB after 0.3 s)", o[23], o[43]);

    // Look ahead.
    set(kAttack, 100); set(kRelease, 300); fresh(); auto without = play(6, false);
    set(kLookAhead, 150); fresh(); auto with = play(6, false);
    CHECK(without[20] - with[20] > 2, "look ahead catches the start of a loud word (%.1f dB without, %.1f with)", without[20], with[20]);
    set(kMode, kModeWrite); points.clear(); fresh(); play(6, true); stop();
    double moved = 99; for (auto& p : points) if (p.t > 1 && p.v < 3) { moved = p.t; break; }
    CHECK(moved < 2.02, "written automation moves early (%.2f s, loud word at 2 s)", moved);
    set(kMode, kModeRide);
    gLevel = [](double) { return -28.f; }; fresh(); o = play(6, false);
    CHECK(std::fabs(o[35] + 20) < 1, "an edited vocal is not ridden from old levels (%.1f dB)", o[35]);

    // Highest and lowest: phrases at 1, 4, 7 and 10 s. The last is faint noise.
    gLevel = [](double t) { return t >= 1 && t < 3 ? -20.f : t >= 4 && t < 6 ? -14.f : t >= 7 && t < 9 ? -30.f : t >= 10 && t < 11.5 ? -55.f : -120.f; };
    play(12, false);
    auto find = [](int which) { Place p = {}; UInt32 z = sizeof(p); AudioUnitGetProperty(au, kPropFind, kAudioUnitScope_Global, which, &p, &z); return p; };
    Place hi1 = find(0), lo1 = find(1);
    CHECK(hi1.found && hi1.seconds >= 3.9 && hi1.seconds < 6 && std::fabs(hi1.db + 14) < 0.5, "highest part found (%.1f s, %.1f dB, beat %.1f)", hi1.seconds, hi1.db, hi1.beat);
    CHECK(std::fabs(hi1.beat - hi1.seconds * 2) < 0.05, "its song beat is right");
    CHECK(lo1.found && lo1.seconds >= 7 && lo1.seconds < 9 && std::fabs(lo1.db + 30) < 0.5, "lowest part found above the floor (%.1f s, %.1f dB)", lo1.seconds, lo1.db);
    set(kFloor, -60); Place lo2 = find(1);
    CHECK(lo2.seconds >= 10 && lo2.seconds < 11.5, "a lower floor finds the fainter part (%.1f s, %.1f dB)", lo2.seconds, lo2.db);
    set(kFloor, -10); CHECK(!find(1).found, "a floor above everything finds nothing"); set(kFloor, -45);

    // Analyze File, on a file longer than an hour.
    auto analyze = [](NSURL* u, double start, bool all, bool target) {
        AnalyzeRequest r = {(__bridge CFURLRef)u, start, all, target};
        AudioUnitSetProperty(au, kPropAnalyze, kAudioUnitScope_Global, 0, &r, sizeof(r)); };
    auto state = [] { AnalyzeStatus a = {}; UInt32 z = sizeof(a); AudioUnitGetProperty(au, kPropAnalyze, kAudioUnitScope_Global, 0, &a, &z); return a; };
    auto wait = [&] { for (int i = 0; i < 600 && state().state == kAnalyzeRunning; ++i) spin(0.05); return state(); };
    NSURL* pod = writeFile(@"level-rider-long.wav", 4500, 44100, [](double t) {
        return t >= 4000 && t < 4005 ? -12.f : t >= 4200 && t < 4205 ? -34.f : std::fmod(t, 10) < 8 ? -22.f : -120.f; });
    analyze(pod, 0, true, true); analyze(nil, 0, false, false);
    CHECK(state().state == kAnalyzeStopped && std::fabs(find(0).seconds - hi1.seconds) < 0.1, "analysis can be stopped without changing anything");
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent(); analyze(pod, 0, true, true); auto a = wait();
    CHECK(a.state == kAnalyzeDone && std::fabs(a.seconds - 4500) < 0.1, "a 75 minute file is analyzed in %.1f seconds", CFAbsoluteTimeGetCurrent() - t0);
    CHECK(std::fabs(get(kTarget) + 22) <= 0.5, "analysis sets Target (%.1f dB)", get(kTarget));
    Place fh = find(0), fl = find(1);
    CHECK(std::fabs(fh.seconds - 4000) < 5 && std::fabs(fl.seconds - 4200) < 5, "highest and lowest found past one hour (%.1f s, %.1f s)", fh.seconds, fl.seconds);
    CHECK(std::fabs(fh.beat - fh.seconds * 2) < 1, "song beat worked out without playing (%.1f)", fh.beat);
    CFPropertyListRef big = nullptr; UInt32 bz = sizeof(big); t0 = CFAbsoluteTimeGetCurrent();
    AudioUnitGetProperty(au, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &big, &bz);
    size_t bytes = [NSPropertyListSerialization dataWithPropertyList:(__bridge id)big format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil].length;
    CHECK(bytes < 500000, "project data stays small (%zu KB, %.0f ms to save)", bytes / 1024, (CFAbsoluteTimeGetCurrent() - t0) * 1000);
    analyze([NSURL fileURLWithPath:@"/etc/hosts"], 0, true, true); CHECK(wait().state == kAnalyzeFailed, "a file that is not audio is refused");

    // The first play after analysis already looks ahead. The file is a different sample rate from the host.
    gLevel = [](double t) { return t < 2 || t >= 4 ? -24.f : -16.f; };
    set(kTarget, -20); set(kAttack, 100); set(kRelease, 300);
    NSURL* shortFile = writeFile(@"level-rider-short.wav", 6, 44100, gLevel);
    analyze(shortFile, 0, true, false); wait(); fresh(); o = play(6, false);
    CHECK(std::fabs(o[20] - with[20]) < 1.5, "first play after analysis looks ahead (%.1f dB)", o[20]);
    analyze(shortFile, 10, false, false); wait(); Place moved2 = find(0);
    CHECK(moved2.seconds < 6, "a second file at the playhead keeps the first (%.1f s)", moved2.seconds);
    for (NSURL* u : @[pod, shortFile]) [NSFileManager.defaultManager removeItemAtURL:u error:nil];
    gLevel = [](double t) { return t >= 1 && t < 3 ? -20.f : t >= 4 && t < 6 ? -14.f : t >= 7 && t < 9 ? -30.f : -120.f; };
    play(17, false); hi1 = find(0); lo1 = find(1);

    CFPropertyListRef st = nullptr; sz = sizeof(st); set(kTarget, -17.5); 
    AudioUnitGetProperty(au, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &st, &sz);
    set(kTarget, -30); AudioUnitSetProperty(au, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &st, sizeof(st));
    CHECK(get(kTarget) == -17.5, "settings save and reload");
    CHECK(std::fabs(find(1).seconds - lo1.seconds) < 0.1 && std::fabs(find(0).beat - hi1.beat) < 0.3, "song levels save and reload");
    MIDIClientRef mc = 0; MIDIPortRef port = 0; MIDIClientCreateWithBlock(CFSTR("Level Rider Test"), &mc, nullptr);
    MIDIInputPortCreateWithBlock(mc, CFSTR("in"), &port, ^(const MIDIPacketList* l, void*) {
        std::vector<Byte> m(l->packet[0].data, l->packet[0].data + l->packet[0].length);
        dispatch_async(dispatch_get_main_queue(), ^{ midi = m; }); });

    // The window, as VoiceOver sees it.
    AudioUnitCocoaViewInfo vi; sz = sizeof(vi);
    CHECK(AudioUnitGetProperty(au, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global, 0, &vi, &sz) == noErr, "window is offered to the host");
    id<AUCocoaUIBase> vf = [NSClassFromString((__bridge NSString*)vi.mCocoaAUViewClass[0]) new];
    NSView* v = [vf uiViewForAudioUnit:au withSize:NSZeroSize];
    for (NSString* look : @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]) {
        NSWindow* w = [[NSWindow alloc] initWithContentRect:v.frame styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
        w.releasedWhenClosed = NO; w.appearance = [NSAppearance appearanceNamed:look]; w.contentView = v; spin(0.4);
        NSBitmapImageRep* r = [v bitmapImageRepForCachingDisplayInRect:v.bounds]; [v cacheDisplayInRect:v.bounds toBitmapImageRep:r];
        [[r representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[NSString stringWithFormat:@"build/%@.png", look] atomically:YES];
        if (look == NSAppearanceNameDarkAqua) {
            puts("VoiceOver elements, in order:");
            NSMutableArray* todo = [NSMutableArray arrayWithObject:v]; int unlabeled = 0;
            while (todo.count) {
                id x = todo[0]; [todo removeObjectAtIndex:0];
                if ([x isAccessibilityElement]) {
                    id val = [x respondsToSelector:@selector(accessibilityValueDescription)] ? [x accessibilityValueDescription] : nil;
                    NSString* name = [x accessibilityLabel] ?: [x accessibilityTitle];
                    if (!name.length) unlabeled++;
                    printf("  %s | %s | %s\n", name.UTF8String ?: "(no name)", [[x accessibilityRole] UTF8String], [[(val ?: [x accessibilityValue]) description] UTF8String] ?: "");
                } else [todo insertObjects:[x accessibilityChildren] ?: @[] atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, [[x accessibilityChildren] count])]];
            }
            CHECK(unlabeled == 0, "every control has a name");
            for (ItemCount i = 0; i < MIDIGetNumberOfSources(); ++i) {
                CFStringRef n = nullptr; MIDIObjectGetStringProperty(MIDIGetSource(i), kMIDIPropertyName, &n);
                if (n && CFEqual(n, CFSTR("Level Rider"))) MIDIPortConnectSource(port, MIDIGetSource(i), nullptr);
            }
            NSMutableArray* bs = [NSMutableArray arrayWithObject:v];
            while (bs.count) { NSView* x = bs[0]; [bs removeObjectAtIndex:0];
                if ([x isKindOfClass:NSButton.class] && [[(NSButton*)x title] isEqual:@"Go to Lowest"]) [(NSButton*)x performClick:nil];
                [bs addObjectsFromArray:x.subviews]; }
            spin(0.3);
            CHECK(midi.size() == 13 && midi[4] == 0x44 && midi[7] == 0x21 && midi[8] == 0 && midi[9] == int(lo1.seconds), "Go to Lowest sends a locate message (%zu bytes)", midi.size());
            float before = get(kTarget); NSView* s = nil; NSMutableArray* q = [NSMutableArray arrayWithObject:v];
            while (q.count && !s) { NSView* x = q[0]; [q removeObjectAtIndex:0];
                if ([x.className isEqual:@"LevelRiderSlider"] && [x.accessibilityLabel isEqual:@"Target"]) s = x; [q addObjectsFromArray:x.subviews]; }
            [s accessibilityPerformIncrement]; spin(0.2);
            CHECK(get(kTarget) == before + 0.5f, "VoiceOver can step a slider (%.1f to %.1f dB)", before, get(kTarget));
        }
        w.contentView = nil; [w close];
    }
    AudioComponentInstanceDispose(au); spin(0.2);
    printf("%d failed\n", fails); return fails != 0;
} }
