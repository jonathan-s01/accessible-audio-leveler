// Level Rider: the Audio Unit (version 2) that hosts such as Logic Pro load.
#import <Cocoa/Cocoa.h>
#include <AudioToolbox/AudioToolbox.h>
#include <AudioUnit/AUCocoaUIView.h>
#include <memory>
#include <mutex>
#include <vector>
#include "Analyze.h"
#include "Engine.h"
#include "Params.h"

namespace {

constexpr int kInputs = 2;   // 0 is the vocal, 1 is the side chain
constexpr int kSlots = 16;

struct Preset { const char* name; float target, boost, cut, attack, release, below; int pauses; };
constexpr Preset kPresets[] = {
    {"Lead Vocal", -20, 6, 6, 150, 400, -45, kPauseHold},
    {"Gentle Vocal", -20, 3, 3, 400, 1000, -45, kPauseHold},
    {"Tight Vocal", -20, 9, 9, 40, 150, -45, kPauseHold},
    {"Speech or Podcast", -19, 9, 6, 200, 600, -50, kPauseReturn},
};
constexpr int kNumPresets = sizeof(kPresets) / sizeof(kPresets[0]);

AudioStreamBasicDescription makeFormat(double rate, UInt32 channels) {
    AudioStreamBasicDescription f = {};
    f.mSampleRate = rate; f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = AudioFormatFlags(kAudioFormatFlagsNativeFloatPacked) | AudioFormatFlags(kAudioFormatFlagIsNonInterleaved);
    f.mBitsPerChannel = 32; f.mChannelsPerFrame = channels; f.mFramesPerPacket = 1;
    f.mBytesPerFrame = f.mBytesPerPacket = 4;
    return f;
}

struct Listener { AudioUnitPropertyID id; AudioUnitPropertyListenerProc proc; void* user; };
struct Notify { std::atomic<AURenderCallback> proc{nullptr}; std::atomic<void*> user{nullptr}; };
struct Source { AURenderCallbackStruct cb{}; AudioUnitConnection conn{}; bool connected = false;
                bool any() const { return connected || cb.inputProc; } };
struct StereoList { AudioBufferList list; AudioBuffer extra; };

struct Rider;
struct Alive { std::mutex lock; Rider* owner; };

struct Rider {
    AudioComponentPlugInInterface plug{};   // must stay first
    AudioComponentDescription desc{};
    AudioComponentInstance self = nullptr;

    std::atomic<float> params[kNumParams];
    AudioStreamBasicDescription inFmt[kInputs], outFmt;
    UInt32 maxFrames = 1156;
    bool ready = false;
    std::atomic<UInt32> bypass{0};
    UInt32 offline = 0, inPlace = 1;
    OSStatus lastError = noErr;
    Source src[kInputs];
    HostCallbackInfo host{};
    AUPreset preset{0, nullptr};
    std::vector<Listener> listeners;
    Notify notifies[kSlots];
    std::vector<float> buf[kInputs][2];
    Engine engine;

    // Shared between the audio thread and the main thread.
    std::atomic<bool> playing{false}, writing{false};
    std::atomic<uint32_t> renders{0};
    std::atomic<double> beatsPerBar{4}, lastSong{-1}, lastBeat{NAN}, lastTempo{0};

    // Main thread only.
    std::shared_ptr<Alive> alive;
    dispatch_source_t timer = nullptr;
    uint32_t lastRenders = 0;
    int idle = 100, quiet = 0;
    float lastSent = 0;
    bool wasPlaying = false, wasLearning = false;
    std::shared_ptr<Job> job;
    bool replaceAll = false;
    AnalyzeStatus analysis{};

    Rider(const AudioComponentDescription* d) : desc(*d) {
        for (int i = 0; i < kNumParams; ++i) params[i] = kParams[i].def;
        inFmt[0] = inFmt[1] = outFmt = makeFormat(44100, 2);
        preset.presetName = CFSTR("Lead Vocal");
    }

    float get(int i) const { return params[i].load(std::memory_order_relaxed); }

    void setLocal(int i, float v) {
        const ParamDef& d = kParams[i];
        if (!std::isfinite(v)) return;
        v = std::clamp(v, d.min, d.max);
        if (d.choices || d.unit == kAudioUnitParameterUnit_Boolean) v = std::round(v);
        if (i == kLearn && v > 0 && get(kLearn) == 0) engine.learnReset = true;
        params[i] = v;
    }

    // ---- Telling the host about changes ----
    void tell(int param, AudioUnitEventType type) {
        AudioUnitEvent e = {};
        e.mEventType = type;
        e.mArgument.mParameter = {self, (AudioUnitParameterID)param, kAudioUnitScope_Global, 0};
        AUEventListenerNotify(nullptr, nullptr, &e);
    }
    void changeAndTell(int param, float v) {
        tell(param, kAudioUnitEvent_BeginParameterChangeGesture);
        setLocal(param, v);
        tell(param, kAudioUnitEvent_ParameterValueChange);
        tell(param, kAudioUnitEvent_EndParameterChangeGesture);
    }
    void sendRide(float v) {
        params[kRideLevel] = std::clamp(v, -12.f, 12.f);
        lastSent = v; quiet = 0;
        tell(kRideLevel, kAudioUnitEvent_ParameterValueChange);
    }

    void startTimer() {
        alive = std::make_shared<Alive>();
        alive->owner = this;
        auto a = alive;
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 25 * NSEC_PER_MSEC, 2 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(timer, ^{
            std::lock_guard<std::mutex> g(a->lock);
            if (a->owner) a->owner->tick();
        });
        dispatch_resume(timer);
    }

    // ---- Analyzing a file ----
    void startAnalysis(const AnalyzeRequest& r) {
        if (job) job->cancel = true;
        job = nullptr;
        if (!r.url) { if (analysis.state == kAnalyzeRunning) analysis = {kAnalyzeStopped, 0, 0}; return; }
        job = std::make_shared<Job>();
        job->start = std::max(0.0, r.start); job->setTarget = r.setTarget; replaceAll = r.replaceAll;
        analysis = {kAnalyzeRunning, 0, 0};
        auto j = job;   // the worker touches only the job, so closing the plug-in is safe
        NSURL* url = (__bridge NSURL*)r.url;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ analyzeFile((__bridge CFURLRef)url, *j); });
    }
    void checkAnalysis() {
        if (!job) return;
        analysis.progress = job->progress;
        if (!job->finished) return;
        auto j = job; job = nullptr;
        if (!j->ok) { analysis = {kAnalyzeFailed, 0, 0}; return; }
        if (replaceAll) engine.map.clearLevels();
        int first = int(std::lround(j->start / SongMap::kBin)), n = std::min(int(j->bins.size()), SongMap::kBins - first);
        for (int i = 0; i < n; ++i) engine.map.put(first + i, j->bins[i]);
        engine.mapChanged = true;
        if (j->setTarget) {   // the same average that Learn Target uses
            double sum = 0; int count = 0;
            for (int i = 0; i + 10 <= n; i += 10) {
                double p = 0; for (int q = 0; q < 10; ++q) p += j->bins[i + q];
                double d = Engine::dB(p / 10);
                if (d > get(kIgnoreBelow)) { sum += d; ++count; }
            }
            if (count >= 10) changeAndTell(kTarget, std::round(float(sum / count) * 2) / 2);
        }
        analysis = {kAnalyzeDone, 1, std::max(0, n) * SongMap::kBin};
    }

    // 40 times a second on the main thread, whether or not the window is open.
    void tick() {
        checkAnalysis();
        uint32_t r = renders;
        idle = r == lastRenders ? idle + 1 : 0;
        lastRenders = r;
        bool now = playing && idle < 20;

        bool shouldWrite = now && int(get(kMode)) == kModeWrite && !bypass;
        float ride = engine.ride;
        if (shouldWrite && !writing) {
            writing = true;
            tell(kRideLevel, kAudioUnitEvent_BeginParameterChangeGesture);
            sendRide(ride);
        } else if (!shouldWrite && writing) {
            sendRide(ride);
            tell(kRideLevel, kAudioUnitEvent_EndParameterChangeGesture);
            writing = false;
        } else if (writing && (std::fabs(ride - lastSent) >= 0.05f || ++quiet >= 10)) {
            sendRide(ride);
        }

        bool learning = get(kLearn) > 0;
        if (learning && wasPlaying && !now && engine.learnBlocks >= 10) {
            changeAndTell(kLearn, 0);   // stopping playback finishes learning
            learning = false;
        }
        if (wasLearning && !learning) {
            int n = engine.learnBlocks;
            if (n >= 10) changeAndTell(kTarget, std::round(float(engine.learnSum / n) * 2) / 2);
        }
        wasLearning = learning;
        wasPlaying = now;
    }

    // ---- Properties ----
    void changed(AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement el) {
        auto copy = listeners;
        for (auto& l : copy) if (l.id == id) l.proc(l.user, self, id, scope, el);
    }

    // The song map is saved with the project: one byte per 10 ms, in half dB steps. 0 means not played.
    NSData* songLevels() {
        int n = engine.map.end;
        NSMutableData* d = [NSMutableData dataWithLength:n];
        auto* b = (uint8_t*)d.mutableBytes;
        for (int i = 0; i < n; ++i) {
            float p = engine.map.at(i);
            b[i] = p < 0 ? 0 : uint8_t(std::clamp(std::lround((Engine::dB(p) + 110) * 2) + 1, 1L, 255L));
        }
        return d;
    }
    static NSData* pack(NSData* d) { return d.length ? [d compressedDataUsingAlgorithm:NSDataCompressionAlgorithmLZFSE error:nil] ?: NSData.data : d; }
    static NSData* unpack(id d) {
        if (![d isKindOfClass:NSData.class] || ![d length]) return nil;
        return [d decompressedDataUsingAlgorithm:NSDataCompressionAlgorithmLZFSE error:nil];
    }
    NSData* songBeats() {
        int n = engine.map.end ? engine.map.end / 100 + 1 : 0;
        std::vector<float> v(n);
        for (int i = 0; i < n; ++i) v[i] = engine.map.beats[i];
        return [NSData dataWithBytes:v.data() length:n * sizeof(float)];
    }
    void restoreSong(NSData* levels, NSData* beats) {
        engine.map.clear();
        if ([levels isKindOfClass:NSData.class]) {
            auto* b = (const uint8_t*)levels.bytes;
            int n = int(std::min<size_t>(levels.length, SongMap::kBins));
            for (int i = 0; i < n; ++i)
                if (b[i]) engine.map.put(i, float(std::pow(10, ((b[i] - 1) / 2.0 - 110 + 0.691) / 10)));
        }
        if ([beats isKindOfClass:NSData.class]) {
            int n = int(std::min<size_t>(beats.length / sizeof(float), SongMap::kSecs));
            std::vector<float> v(n);
            memcpy(v.data(), beats.bytes, n * sizeof(float));
            for (int i = 0; i < n; ++i) engine.map.beats[i] = v[i];
        }
    }

    Place find(bool lowest) {
        Found f = lowest ? findLowest(engine.map, get(kFloor)) : findHighest(engine.map);
        Place p = {f.ok, float(f.db), f.seconds, -1, beatsPerBar};
        int s = int(f.seconds);
        float a = engine.map.beats[s], b = s + 1 < SongMap::kSecs ? engine.map.beats[s + 1].load() : NAN;
        float before = s ? engine.map.beats[s - 1].load() : NAN;
        if (f.ok && std::isfinite(a)) {
            double perSec = std::isfinite(b) ? b - a : std::isfinite(before) ? a - before : 0;
            p.beat = a + perSec * (f.seconds - s);
        } else if (f.ok && lastTempo > 0 && std::isfinite(lastBeat.load())) {
            // Not played yet: work it out from the tempo at the playhead.
            p.beat = lastBeat + (f.seconds - lastSong) * lastTempo / 60;
        }
        return p;
    }

    CFDictionaryRef copyState() {
        NSMutableDictionary* values = [NSMutableDictionary dictionary];
        for (int i = 0; i < kNumParams; ++i)
            if (kParams[i].saved) values[@(kParams[i].name)] = @(get(i));
        NSDictionary* d = @{
            @kAUPresetVersionKey: @1, @kAUPresetTypeKey: @(desc.componentType),
            @kAUPresetSubtypeKey: @(desc.componentSubType),
            @kAUPresetManufacturerKey: @(desc.componentManufacturer),
            @kAUPresetNameKey: (__bridge NSString*)preset.presetName, @"LevelRider": values, @"SongLevelsPacked": pack(songLevels()), @"SongBeats": songBeats() };
        return (CFDictionaryRef)CFBridgingRetain(d);
    }

    void setPreset(SInt32 number, CFStringRef name) {
        CFStringRef old = preset.presetName;
        preset.presetNumber = number;
        preset.presetName = CFStringCreateCopy(nullptr, name ? name : CFSTR("Untitled"));
        if (old) CFRelease(old);
    }

    OSStatus restoreState(CFPropertyListRef plist) {
        NSDictionary* d = (__bridge NSDictionary*)plist;
        if (![d isKindOfClass:NSDictionary.class]) return kAudioUnitErr_InvalidPropertyValue;
        id sub = d[@kAUPresetSubtypeKey], man = d[@kAUPresetManufacturerKey], values = d[@"LevelRider"];
        if (![sub isKindOfClass:NSNumber.class] || ![man isKindOfClass:NSNumber.class] ||
            [sub unsignedIntValue] != desc.componentSubType ||
            [man unsignedIntValue] != desc.componentManufacturer)
            return kAudioUnitErr_InvalidPropertyValue;
        restoreSong(unpack(d[@"SongLevelsPacked"]) ?: d[@"SongLevels"], d[@"SongBeats"]);
        if ([values isKindOfClass:NSDictionary.class]) {
            for (int i = 0; i < kNumParams; ++i) {
                if (!kParams[i].saved) continue;
                id v = values[@(kParams[i].name)];
                setLocal(i, [v isKindOfClass:NSNumber.class] ? [v floatValue] : kParams[i].def);
            }
            id old = values[@"Response Time"];   // version 0.1
            if ([old isKindOfClass:NSNumber.class]) { setLocal(kAttack, [old floatValue]); setLocal(kRelease, [old floatValue]); }
        }
        id name = d[@kAUPresetNameKey];
        setPreset(-1, [name isKindOfClass:NSString.class] ? (__bridge CFStringRef)name : nullptr);
        return noErr;
    }

    OSStatus info(AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement el, UInt32* size, Boolean* write) {
        UInt32 s = 0; Boolean w = false;
        bool global = scope == kAudioUnitScope_Global;
        auto busOK = [&] { return scope == kAudioUnitScope_Input ? el < kInputs : scope == kAudioUnitScope_Output ? el == 0 : false; };
        switch (id) {
        case kAudioUnitProperty_StreamFormat:
            if (!(global && el == 0) && !busOK()) return scope > kAudioUnitScope_Output ? kAudioUnitErr_InvalidScope : kAudioUnitErr_InvalidElement;
            s = sizeof(AudioStreamBasicDescription); w = true; break;
        case kAudioUnitProperty_SampleRate:
            if (!global && !busOK()) return kAudioUnitErr_InvalidElement;
            s = sizeof(Float64); w = true; break;
        case kAudioUnitProperty_ElementCount:
            if (scope > kAudioUnitScope_Output) return kAudioUnitErr_InvalidScope;
            s = sizeof(UInt32); break;
        case kAudioUnitProperty_MakeConnection:
            if (scope != kAudioUnitScope_Input) return kAudioUnitErr_InvalidScope;
            if (el >= kInputs) return kAudioUnitErr_InvalidElement;
            s = sizeof(AudioUnitConnection); w = true; break;
        case kAudioUnitProperty_SetRenderCallback:
            if (scope != kAudioUnitScope_Input) return kAudioUnitErr_InvalidScope;
            if (el >= kInputs) return kAudioUnitErr_InvalidElement;
            s = sizeof(AURenderCallbackStruct); w = true; break;
        case kAudioUnitProperty_ElementName:
            if (!busOK()) return kAudioUnitErr_InvalidElement;
            s = sizeof(CFStringRef); break;
        case kAudioUnitProperty_ParameterList:
            s = global ? kNumParams * sizeof(AudioUnitParameterID) : 0; break;
        case kAudioUnitProperty_ParameterInfo:
            if (!global) return kAudioUnitErr_InvalidScope;
            if (el >= kNumParams) return kAudioUnitErr_InvalidParameter;
            s = sizeof(AudioUnitParameterInfo); break;
        case kAudioUnitProperty_ParameterValueStrings:
            if (!global) return kAudioUnitErr_InvalidScope;
            if (el >= kNumParams || !kParams[el].choices) return kAudioUnitErr_InvalidProperty;
            s = sizeof(CFArrayRef); break;
        case kPropFind:
            if (!global || el > 1) return kAudioUnitErr_InvalidElement;
            s = sizeof(Place); break;
        default:
            if (!global) return kAudioUnitErr_InvalidProperty;
            switch (id) {
            case kAudioUnitProperty_ClassInfo: s = sizeof(CFPropertyListRef); w = true; break;
            case kAudioUnitProperty_Latency: case kAudioUnitProperty_TailTime: s = sizeof(Float64); break;
            case kAudioUnitProperty_SupportedNumChannels: s = 2 * sizeof(AUChannelInfo); break;
            case kAudioUnitProperty_MaximumFramesPerSlice: case kAudioUnitProperty_BypassEffect:
            case kAudioUnitProperty_InPlaceProcessing: case kAudioUnitProperty_OfflineRender:
                s = sizeof(UInt32); w = true; break;
            case kAudioUnitProperty_LastRenderError: s = sizeof(OSStatus); break;
            case kAudioUnitProperty_HostCallbacks: s = sizeof(HostCallbackInfo); w = true; break;
            case kAudioUnitProperty_PresentPreset: s = sizeof(AUPreset); w = true; break;
            case kAudioUnitProperty_FactoryPresets: s = sizeof(CFArrayRef); break;
            case kAudioUnitProperty_CocoaUI: s = sizeof(AudioUnitCocoaViewInfo); break;
            case kPropWriting: s = sizeof(UInt32); break;
            case kPropScan: s = sizeof(ScanInfo); break;
            case kPropAnalyze: s = sizeof(AnalyzeStatus); w = true; break;
            default: return kAudioUnitErr_InvalidProperty;
            }
        }
        if (size) *size = s;
        if (write) *write = w;
        return noErr;
    }

    AudioStreamBasicDescription& fmt(AudioUnitScope scope, AudioUnitElement el) {
        return scope == kAudioUnitScope_Input ? inFmt[el] : outFmt;
    }

    OSStatus getProp(AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement el, void* out, UInt32* size) {
        UInt32 need = 0;
        OSStatus e = info(id, scope, el, &need, nullptr);
        if (e) return e;
        if (!size) return kAudio_ParamError;
        if (!out) { *size = need; return noErr; }
        if (*size < need) return kAudioUnitErr_InvalidPropertyValue;
        *size = need;
        switch (id) {
        case kAudioUnitProperty_StreamFormat: *(AudioStreamBasicDescription*)out = fmt(scope, el); break;
        case kAudioUnitProperty_SampleRate: *(Float64*)out = fmt(scope, el).mSampleRate; break;
        case kAudioUnitProperty_ElementCount: *(UInt32*)out = scope == kAudioUnitScope_Input ? kInputs : 1; break;
        case kAudioUnitProperty_ElementName:
            *(CFStringRef*)out = (CFStringRef)CFRetain(scope == kAudioUnitScope_Output ? CFSTR("Output") : el ? CFSTR("Side Chain Music") : CFSTR("Vocal")); break;
        case kAudioUnitProperty_ParameterList:
            for (int i = 0; i < int(need / sizeof(AudioUnitParameterID)); ++i) ((AudioUnitParameterID*)out)[i] = kOrder[i]; break;
        case kAudioUnitProperty_ParameterInfo: {
            auto& p = *(AudioUnitParameterInfo*)out; const ParamDef& d = kParams[el];
            p = {};
            strlcpy(p.name, d.name, sizeof(p.name));
            p.cfNameString = CFStringCreateWithCString(nullptr, d.name, kCFStringEncodingUTF8);
            p.unit = d.unit; p.minValue = d.min; p.maxValue = d.max; p.defaultValue = d.def;
            p.flags = kAudioUnitParameterFlag_IsReadable | kAudioUnitParameterFlag_HasCFNameString | kAudioUnitParameterFlag_CFNameRelease;
            if (d.readOnly) p.flags |= kAudioUnitParameterFlag_MeterReadOnly;
            else p.flags |= kAudioUnitParameterFlag_IsWritable;
            if (!d.choices && d.unit != kAudioUnitParameterUnit_Boolean) p.flags |= kAudioUnitParameterFlag_IsHighResolution;
            break; }
        case kAudioUnitProperty_ParameterValueStrings:
            *(CFArrayRef*)out = (CFArrayRef)CFBridgingRetain([@(kParams[el].choices) componentsSeparatedByString:@"|"]); break;
        case kAudioUnitProperty_ClassInfo: *(CFPropertyListRef*)out = copyState(); break;
        case kAudioUnitProperty_Latency: case kAudioUnitProperty_TailTime: *(Float64*)out = 0; break;
        case kAudioUnitProperty_SupportedNumChannels: ((AUChannelInfo*)out)[0] = {1, 1}; ((AUChannelInfo*)out)[1] = {2, 2}; break;
        case kAudioUnitProperty_MaximumFramesPerSlice: *(UInt32*)out = maxFrames; break;
        case kAudioUnitProperty_BypassEffect: *(UInt32*)out = bypass; break;
        case kAudioUnitProperty_InPlaceProcessing: *(UInt32*)out = inPlace; break;
        case kAudioUnitProperty_OfflineRender: *(UInt32*)out = offline; break;
        case kAudioUnitProperty_LastRenderError: *(OSStatus*)out = lastError; lastError = noErr; break;
        case kAudioUnitProperty_HostCallbacks: *(HostCallbackInfo*)out = host; break;
        case kAudioUnitProperty_PresentPreset: *(AUPreset*)out = preset; if (preset.presetName) CFRetain(preset.presetName); break;
        case kAudioUnitProperty_FactoryPresets: {
            static AUPreset* list = [] {
                auto* l = new AUPreset[kNumPresets];
                for (int i = 0; i < kNumPresets; ++i) l[i] = {i, CFStringCreateWithCString(nullptr, kPresets[i].name, kCFStringEncodingUTF8)};
                return l; }();
            CFMutableArrayRef a = CFArrayCreateMutable(nullptr, kNumPresets, nullptr);
            for (int i = 0; i < kNumPresets; ++i) CFArrayAppendValue(a, &list[i]);
            *(CFArrayRef*)out = a; break; }
        case kAudioUnitProperty_CocoaUI: {
            CFBundleRef b = CFBundleGetBundleWithIdentifier(CFSTR(BUNDLE_ID));
            if (!b) return kAudioUnitErr_InvalidProperty;
            auto& v = *(AudioUnitCocoaViewInfo*)out;
            v.mCocoaAUViewBundleLocation = CFBundleCopyBundleURL(b);
            v.mCocoaAUViewClass[0] = CFStringCreateCopy(nullptr, CFSTR("LevelRiderViewFactory"));
            break; }
        case kPropWriting: *(UInt32*)out = writing; break;
        case kPropScan: *(ScanInfo*)out = {engine.map.end * SongMap::kBin, engine.lookingAhead && playing && idle < 20,
            engine.mismatched && playing && idle < 20, lastSong}; break;
        case kPropAnalyze: *(AnalyzeStatus*)out = analysis; break;
        case kPropFind: *(Place*)out = find(el == 1); break;
        default: return kAudioUnitErr_PropertyNotInUse;
        }
        return noErr;
    }

    OSStatus setProp(AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement el, const void* in, UInt32 size) {
        UInt32 need = 0; Boolean canWrite = false;
        OSStatus e = info(id, scope, el, &need, &canWrite);
        if (e) return e;
        if (!canWrite) return kAudioUnitErr_PropertyNotWritable;
        if (id == kAudioUnitProperty_HostCallbacks) {   // older hosts pass a shorter struct
            host = {};
            if (in) memcpy(&host, in, std::min<size_t>(size, sizeof(host)));
            return noErr;
        }
        if (id == kPropAnalyze) {
            if (!in || size < sizeof(AnalyzeRequest)) return kAudioUnitErr_InvalidPropertyValue;
            startAnalysis(*(const AnalyzeRequest*)in);
            return noErr;
        }
        if (!in) {   // clearing an input
            if (id == kAudioUnitProperty_MakeConnection || id == kAudioUnitProperty_SetRenderCallback) { src[el] = {}; return noErr; }
            return kAudioUnitErr_InvalidPropertyValue;
        }
        if (size < need) return kAudioUnitErr_InvalidPropertyValue;
        switch (id) {
        case kAudioUnitProperty_StreamFormat: {
            if (ready) return kAudioUnitErr_Initialized;
            auto f = *(const AudioStreamBasicDescription*)in;
            auto want = makeFormat(f.mSampleRate, f.mChannelsPerFrame);
            if (f.mFormatID != want.mFormatID || f.mBitsPerChannel != 32 || !(f.mSampleRate > 0) ||
                !(f.mFormatFlags & kAudioFormatFlagIsFloat) || !(f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ||
                (f.mFormatFlags & kAudioFormatFlagIsBigEndian) || f.mBytesPerFrame != 4 ||
                f.mChannelsPerFrame < 1 || f.mChannelsPerFrame > 2) return kAudioUnitErr_FormatNotSupported;
            fmt(scope, el) = want;
            changed(id, scope, el); break; }
        case kAudioUnitProperty_SampleRate: {
            if (ready) return kAudioUnitErr_Initialized;
            double r = *(const Float64*)in;
            if (!(r > 0)) return kAudioUnitErr_InvalidPropertyValue;
            fmt(scope, el).mSampleRate = r;
            changed(kAudioUnitProperty_StreamFormat, scope, el); break; }
        case kAudioUnitProperty_MakeConnection: {
            auto c = *(const AudioUnitConnection*)in;
            src[el] = {}; src[el].conn = c; src[el].connected = c.sourceAudioUnit != nullptr; break; }
        case kAudioUnitProperty_SetRenderCallback:
            src[el] = {}; src[el].cb = *(const AURenderCallbackStruct*)in; break;
        case kAudioUnitProperty_MaximumFramesPerSlice:
            if (ready) return kAudioUnitErr_Initialized;
            maxFrames = *(const UInt32*)in; changed(id, scope, el); break;
        case kAudioUnitProperty_BypassEffect: bypass = *(const UInt32*)in != 0; changed(id, scope, el); break;
        case kAudioUnitProperty_InPlaceProcessing: inPlace = *(const UInt32*)in; break;
        case kAudioUnitProperty_OfflineRender: offline = *(const UInt32*)in; break;
        case kAudioUnitProperty_ClassInfo:
            e = restoreState(*(const CFPropertyListRef*)in);
            if (e) return e;
            changed(kAudioUnitProperty_PresentPreset, kAudioUnitScope_Global, 0); break;
        case kAudioUnitProperty_PresentPreset: {
            auto p = *(const AUPreset*)in;
            if (p.presetNumber >= 0) {
                if (p.presetNumber >= kNumPresets) return kAudioUnitErr_InvalidPropertyValue;
                const Preset& q = kPresets[p.presetNumber];
                setLocal(kTarget, q.target); setLocal(kMaxBoost, q.boost); setLocal(kMaxCut, q.cut);
                setLocal(kAttack, q.attack); setLocal(kRelease, q.release); setLocal(kIgnoreBelow, q.below); setLocal(kPauses, q.pauses);
                CFStringRef n = CFStringCreateWithCString(nullptr, q.name, kCFStringEncodingUTF8);
                setPreset(p.presetNumber, n); CFRelease(n);
                for (int i : {kTarget, kMaxBoost, kMaxCut, kAttack, kRelease, kIgnoreBelow, kPauses}) tell(i, kAudioUnitEvent_ParameterValueChange);
            } else setPreset(p.presetNumber, p.presetName);
            changed(id, scope, el); break; }
        default: return kAudioUnitErr_PropertyNotWritable;
        }
        return noErr;
    }

    // ---- Audio ----
    OSStatus initialize() {
        if (ready) return noErr;
        if (inFmt[0].mChannelsPerFrame != outFmt.mChannelsPerFrame || inFmt[0].mSampleRate != outFmt.mSampleRate)
            return kAudioUnitErr_FormatNotSupported;
        for (auto& bus : buf) for (auto& ch : bus) ch.assign(maxFrames, 0.f);
        engine.setup(outFmt.mSampleRate);
        ready = true;
        return noErr;
    }

    OSStatus pull(int bus, AudioUnitRenderActionFlags* flags, const AudioTimeStamp* ts, UInt32 n, float** out) {
        int ch = inFmt[bus].mChannelsPerFrame;
        StereoList sl; AudioBufferList* l = &sl.list;
        l->mNumberBuffers = ch;
        for (int c = 0; c < ch; ++c) l->mBuffers[c] = {1, UInt32(n * 4), buf[bus][c].data()};
        AudioUnitRenderActionFlags f = 0;
        OSStatus e = src[bus].connected
            ? AudioUnitRender(src[bus].conn.sourceAudioUnit, &f, ts, src[bus].conn.sourceOutputNumber, n, l)
            : src[bus].cb.inputProc(src[bus].cb.inputProcRefCon, &f, ts, bus, n, l);
        if (e) return e;
        // The source may hand back its own memory. Copy it, so it is never changed.
        for (int c = 0; c < ch; ++c) {
            float* own = buf[bus][c].data();
            if (l->mBuffers[c].mData && l->mBuffers[c].mData != own) memcpy(own, l->mBuffers[c].mData, n * 4);
            if (f & kAudioUnitRenderAction_OutputIsSilence) memset(own, 0, n * 4);
            out[c] = own;
        }
        return noErr;
    }

    void callNotifies(AudioUnitRenderActionFlags f, const AudioTimeStamp* ts, UInt32 n, AudioBufferList* io) {
        for (auto& s : notifies) if (auto p = s.proc.load()) { auto g = f; p(s.user, &g, ts, 0, n, io); }
    }

    void noteTempo(double song) {
        Float64 beat = 0, tempo = 0;
        lastSong = song;
        if (!host.beatAndTempoProc || host.beatAndTempoProc(host.hostUserData, &beat, &tempo)) return;
        lastBeat = beat; lastTempo = tempo;
    }

    // Notes the song beat at each whole second, so places can be given as a bar and beat.
    void noteBeats(double song, double length) {
        int sec = int(std::ceil(song));
        if (sec >= song + length || sec >= SongMap::kSecs || !host.beatAndTempoProc) return;
        Float64 beat = 0, tempo = 0;
        if (host.beatAndTempoProc(host.hostUserData, &beat, &tempo)) return;
        engine.map.beats[sec] = float(beat + (sec - song) * tempo / 60);
        if (host.musicalTimeLocationProc) {
            UInt32 toNext = 0, den = 0; Float32 num = 0; Float64 down = 0;
            if (!host.musicalTimeLocationProc(host.hostUserData, &toNext, &num, &den, &down) && num > 0 && den > 0)
                beatsPerBar = num * 4.0 / den;
        }
    }

    OSStatus renderCore(AudioUnitRenderActionFlags* flags, const AudioTimeStamp* ts, UInt32 n, AudioBufferList* io) {
        if (!src[0].any()) return kAudioUnitErr_NoConnection;
        float *voc[2], *mus[2];
        OSStatus e = pull(0, flags, ts, n, voc);
        if (e) return e;
        bool haveMusic = src[1].any() && inFmt[1].mSampleRate == outFmt.mSampleRate && pull(1, flags, ts, n, mus) == noErr;
        int ch = outFmt.mChannelsPerFrame;

        Boolean isPlaying = true; double song = -1;
        if (host.transportStateProc2) {
            Boolean rec = false, chg = false, cyc = false; Float64 pos = 0, a = 0, b = 0;
            if (host.transportStateProc2(host.hostUserData, &isPlaying, &rec, &chg, &pos, &cyc, &a, &b)) isPlaying = false;
            song = pos / outFmt.mSampleRate;
        } else if (host.transportStateProc) {
            Boolean chg = false, cyc = false; Float64 pos = 0, a = 0, b = 0;
            if (host.transportStateProc(host.hostUserData, &isPlaying, &chg, &pos, &cyc, &a, &b)) isPlaying = false;
            song = pos / outFmt.mSampleRate;
        } else isPlaying = false;
        playing = isPlaying;
        if (song >= 0) noteTempo(song);
        if (!isPlaying || !(song >= 0)) song = -1;
        else noteBeats(song, double(n) / outFmt.mSampleRate);
        renders++;

        if (!bypass) {
            Settings s;
            s.target = get(kTarget); s.maxBoost = get(kMaxBoost); s.maxCut = get(kMaxCut);
            s.attackMs = get(kAttack); s.releaseMs = get(kRelease); s.lookAheadMs = get(kLookAhead); s.ignoreBelow = get(kIgnoreBelow);
            s.returnToZero = get(kPauses) > 0.5f; s.music = get(kMusic) / 100; s.output = get(kOutput);
            s.follow = int(get(kMode)) == kModeFollow; s.rideLevel = get(kRideLevel); s.learn = get(kLearn) > 0.5f;
            engine.process(voc, ch, haveMusic ? mus : nullptr, inFmt[1].mChannelsPerFrame, n, s, song);
        }
        for (int c = 0; c < ch; ++c) {
            auto& b = io->mBuffers[c];
            if (b.mData) memcpy(b.mData, voc[c], n * 4); else b.mData = voc[c];
            b.mDataByteSize = n * 4;
        }
        if (flags) *flags &= ~kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }

    OSStatus render(AudioUnitRenderActionFlags* flags, const AudioTimeStamp* ts, UInt32 bus, UInt32 n, AudioBufferList* io) {
        if (!ts || !io) return kAudio_ParamError;
        OSStatus e = noErr;
        if (!ready) e = kAudioUnitErr_Uninitialized;
        else if (bus != 0) e = kAudioUnitErr_InvalidElement;
        else if (n > maxFrames) e = kAudioUnitErr_TooManyFramesToProcess;
        else if (io->mNumberBuffers != outFmt.mChannelsPerFrame) e = kAudioUnitErr_FormatNotSupported;
        for (UInt32 c = 0; !e && c < io->mNumberBuffers; ++c)
            if (io->mBuffers[c].mData && io->mBuffers[c].mDataByteSize < n * 4) e = kAudio_ParamError;
        if (e) { lastError = e; return e; }
        AudioUnitRenderActionFlags f = flags ? *flags : 0;
        callNotifies(f | kAudioUnitRenderAction_PreRender, ts, n, io);
        e = n ? renderCore(flags, ts, n, io) : noErr;
        if (e) lastError = e;
        callNotifies(f | kAudioUnitRenderAction_PostRender | (e ? kAudioUnitRenderAction_PostRenderError : 0), ts, n, io);
        return e;
    }
};

// ---- C entry points ----
#define R ((Rider*)self)
OSStatus xOpen(void* self, AudioComponentInstance i) { R->self = i; R->startTimer(); return noErr; }
OSStatus xClose(void* self) {
    if (R->timer) dispatch_source_cancel(R->timer);
    if (R->job) R->job->cancel = true;
    if (R->alive) { std::lock_guard<std::mutex> g(R->alive->lock); R->alive->owner = nullptr; }
    if (R->preset.presetName) CFRelease(R->preset.presetName);
    delete R;
    return noErr;
}
OSStatus xInit(void* self) { return R->initialize(); }
OSStatus xUninit(void* self) { R->ready = false; return noErr; }
OSStatus xInfo(void* self, AudioUnitPropertyID i, AudioUnitScope s, AudioUnitElement e, UInt32* z, Boolean* w) { return R->info(i, s, e, z, w); }
OSStatus xGetProp(void* self, AudioUnitPropertyID i, AudioUnitScope s, AudioUnitElement e, void* d, UInt32* z) { return R->getProp(i, s, e, d, z); }
OSStatus xSetProp(void* self, AudioUnitPropertyID i, AudioUnitScope s, AudioUnitElement e, const void* d, UInt32 z) { return R->setProp(i, s, e, d, z); }
OSStatus xAddL(void* self, AudioUnitPropertyID i, AudioUnitPropertyListenerProc p, void* u) { R->listeners.push_back({i, p, u}); return noErr; }
OSStatus xRemL(void* self, AudioUnitPropertyID i, AudioUnitPropertyListenerProc p) {
    std::erase_if(R->listeners, [&](auto& l) { return l.id == i && l.proc == p; }); return noErr; }
OSStatus xRemLU(void* self, AudioUnitPropertyID i, AudioUnitPropertyListenerProc p, void* u) {
    std::erase_if(R->listeners, [&](auto& l) { return l.id == i && l.proc == p && l.user == u; }); return noErr; }
OSStatus xAddN(void* self, AURenderCallback p, void* u) {
    for (auto& n : R->notifies) if (!n.proc.load()) { n.user = u; n.proc = p; return noErr; }
    return kAudio_MemFullError; }
OSStatus xRemN(void* self, AURenderCallback p, void* u) {
    for (auto& n : R->notifies) if (n.proc.load() == p && n.user.load() == u) n.proc = nullptr;
    return noErr; }
OSStatus xGetParam(void* self, AudioUnitParameterID i, AudioUnitScope s, AudioUnitElement e, AudioUnitParameterValue* v) {
    if (s != kAudioUnitScope_Global) return kAudioUnitErr_InvalidScope;
    if (e != 0) return kAudioUnitErr_InvalidElement;
    if (i >= kNumParams) return kAudioUnitErr_InvalidParameter;
    if (!v) return kAudio_ParamError;
    *v = i == kVocalLevel ? std::clamp(R->engine.level.load(), -100.f, 12.f) : i == kCurrentRide ? R->engine.ride.load() : R->get(i);
    return noErr; }
OSStatus xSetParam(void* self, AudioUnitParameterID i, AudioUnitScope s, AudioUnitElement e, AudioUnitParameterValue v, UInt32) {
    if (s != kAudioUnitScope_Global) return kAudioUnitErr_InvalidScope;
    if (e != 0) return kAudioUnitErr_InvalidElement;
    if (i >= kNumParams) return kAudioUnitErr_InvalidParameter;
    // While writing, old automation from the host must not replace the new ride.
    if (kParams[i].readOnly || (i == kRideLevel && R->writing)) return noErr;
    R->setLocal(i, v);
    return noErr; }
OSStatus xSched(void* self, const AudioUnitParameterEvent* ev, UInt32 n) {
    for (UInt32 k = 0; k < n; ++k) {
        float v = ev[k].eventType == kParameterEvent_Immediate ? ev[k].eventValues.immediate.value : ev[k].eventValues.ramp.endValue;
        if (OSStatus e = xSetParam(self, ev[k].parameter, ev[k].scope, ev[k].element, v, 0)) return e;
    }
    return noErr; }
OSStatus xRender(void* self, AudioUnitRenderActionFlags* f, const AudioTimeStamp* t, UInt32 b, UInt32 n, AudioBufferList* l) { return R->render(f, t, b, n, l); }
OSStatus xReset(void* self, AudioUnitScope, AudioUnitElement) { if (R->ready) R->engine.reset(); return noErr; }
#undef R

AudioComponentMethod lookup(SInt16 sel) {
    switch (sel) {
    case kAudioUnitInitializeSelect: return (AudioComponentMethod)xInit;
    case kAudioUnitUninitializeSelect: return (AudioComponentMethod)xUninit;
    case kAudioUnitGetPropertyInfoSelect: return (AudioComponentMethod)xInfo;
    case kAudioUnitGetPropertySelect: return (AudioComponentMethod)xGetProp;
    case kAudioUnitSetPropertySelect: return (AudioComponentMethod)xSetProp;
    case kAudioUnitAddPropertyListenerSelect: return (AudioComponentMethod)xAddL;
    case kAudioUnitRemovePropertyListenerSelect: return (AudioComponentMethod)xRemL;
    case kAudioUnitRemovePropertyListenerWithUserDataSelect: return (AudioComponentMethod)xRemLU;
    case kAudioUnitAddRenderNotifySelect: return (AudioComponentMethod)xAddN;
    case kAudioUnitRemoveRenderNotifySelect: return (AudioComponentMethod)xRemN;
    case kAudioUnitGetParameterSelect: return (AudioComponentMethod)xGetParam;
    case kAudioUnitSetParameterSelect: return (AudioComponentMethod)xSetParam;
    case kAudioUnitScheduleParametersSelect: return (AudioComponentMethod)xSched;
    case kAudioUnitRenderSelect: return (AudioComponentMethod)xRender;
    case kAudioUnitResetSelect: return (AudioComponentMethod)xReset;
    default: return nullptr;
    }
}
} // namespace

extern "C" __attribute__((visibility("default")))
AudioComponentPlugInInterface* LevelRiderFactory(const AudioComponentDescription* d) {
    auto* r = new Rider(d);
    r->plug.Open = xOpen; r->plug.Close = xClose; r->plug.Lookup = lookup; r->plug.reserved = nullptr;
    return &r->plug;
}
