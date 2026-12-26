// Level Rider: parameters shared by the audio engine, the Audio Unit and the window.
#pragma once
#include <AudioToolbox/AudioToolbox.h>

enum ParamID : AudioUnitParameterID {
    kTarget = 0, kMaxBoost, kMaxCut, kAttack, kIgnoreBelow, kPauses,
    kMusic, kOutput, kMode, kRideLevel, kLearn,
    kVocalLevel, kCurrentRide,          // read-only
    kRelease, kLookAhead, kFloor,
    kNumParams
};
enum Mode { kModeRide = 0, kModeWrite = 1, kModeFollow = 2 };
enum Pauses { kPauseHold = 0, kPauseReturn = 1 };

// Read-only UInt32: 1 while automation is being sent to the host.
constexpr AudioUnitPropertyID kPropWriting = 64001;
// Read-only ScanInfo.
constexpr AudioUnitPropertyID kPropScan = 64002;
// Read-only Place. Element 0 is the highest part, element 1 the lowest.
constexpr AudioUnitPropertyID kPropFind = 64003;

// Write an AnalyzeRequest to start reading a file (a null url stops it). Read an AnalyzeStatus.
constexpr AudioUnitPropertyID kPropAnalyze = 64004;

struct AnalyzeRequest { CFURLRef url; Float64 start; UInt32 replaceAll; UInt32 setTarget; };
enum AnalyzeState : UInt32 { kAnalyzeIdle, kAnalyzeRunning, kAnalyzeDone, kAnalyzeFailed, kAnalyzeStopped };
struct AnalyzeStatus { UInt32 state; Float32 progress; Float64 seconds; };
// position: where the playhead was last seen, in seconds, or negative if unknown.
struct ScanInfo { Float64 seconds; UInt32 lookingAhead; UInt32 mismatched; Float64 position; };
struct Place { UInt32 found; Float32 db; Float64 seconds; Float64 beat; Float64 beatsPerBar; };  // beat < 0: unknown

struct ParamDef {
    const char* name;
    AudioUnitParameterUnit unit;
    float min, max, def, step;
    const char* choices;   // separated by '|', or null
    bool readOnly;
    bool saved;
    const char* help;
};

inline constexpr ParamDef kParams[kNumParams] = {
    {"Target", kAudioUnitParameterUnit_Decibels, -45, -6, -20, 0.5f, nullptr, false, true,
     "The level the vocal is held to."},
    {"Max Boost", kAudioUnitParameterUnit_Decibels, 0, 12, 6, 0.5f, nullptr, false, true,
     "The most that quiet words are turned up."},
    {"Max Cut", kAudioUnitParameterUnit_Decibels, 0, 12, 6, 0.5f, nullptr, false, true,
     "The most that loud words are turned down."},
    {"Attack", kAudioUnitParameterUnit_Milliseconds, 10, 2000, 150, 10, nullptr, false, true,
     "How quickly loud words are turned down. Lower is faster."},
    {"Ignore Below", kAudioUnitParameterUnit_Decibels, -80, -20, -45, 1, nullptr, false, true,
     "Sound quieter than this counts as a pause, so breaths and noise are not turned up."},
    {"In Pauses", kAudioUnitParameterUnit_Indexed, 0, 1, 0, 1, "Hold level|Return to zero", false, true,
     "What the level does between phrases."},
    {"Follow Music", kAudioUnitParameterUnit_Percent, 0, 100, 0, 5, nullptr, false, true,
     "How much the vocal rises and falls with the music. Needs a side chain."},
    {"Output", kAudioUnitParameterUnit_Decibels, -12, 12, 0, 0.5f, nullptr, false, true,
     "Overall volume after riding."},
    {"Mode", kAudioUnitParameterUnit_Indexed, 0, 2, 0, 1,
     "Ride live|Write automation|Follow automation", false, true,
     "Ride live, write the ride as automation, or play written automation back."},
    {"Ride Level", kAudioUnitParameterUnit_Decibels, -12, 12, 0, 0.5f, nullptr, false, true,
     "The automated level."},
    {"Learn Target", kAudioUnitParameterUnit_Boolean, 0, 1, 0, 1, nullptr, false, false,
     "Listens to the vocal and sets Target to its average level."},
    {"Vocal Level", kAudioUnitParameterUnit_Decibels, -100, 12, -100, 1, nullptr, true, false, ""},
    {"Current Ride", kAudioUnitParameterUnit_Decibels, -12, 12, 0, 1, nullptr, true, false, ""},
    {"Release", kAudioUnitParameterUnit_Milliseconds, 10, 3000, 400, 10, nullptr, false, true,
     "How quickly the level comes back up. Lower is faster."},
    {"Look Ahead", kAudioUnitParameterUnit_Milliseconds, 0, 500, 100, 10, nullptr, false, true,
     "How early the level starts to move. Works on parts that have already been played once. 0 turns it off."},
    {"Lowest Floor", kAudioUnitParameterUnit_Decibels, -80, -10, -45, 1, nullptr, false, true,
     "Go to Lowest skips anything quieter than this."},
};
// The order hosts show them in.
inline constexpr AudioUnitParameterID kOrder[kNumParams] = {
    kMode, kTarget, kLearn, kMaxBoost, kMaxCut, kAttack, kRelease, kLookAhead, kIgnoreBelow, kPauses,
    kMusic, kOutput, kFloor, kRideLevel, kVocalLevel, kCurrentRide};
