// Reads a whole audio file in the background and works out its level every 10 ms.
#pragma once
#include <AudioToolbox/AudioToolbox.h>
#include <memory>
#include <vector>
#include "Engine.h"

struct Job {
    // Set before starting.
    double start = 0; bool setTarget = false;
    // Written by the worker.
    std::atomic<bool> cancel{false}, finished{false};
    std::atomic<float> progress{0};
    std::vector<float> bins; bool ok = false;   // read only after finished
};

inline void analyzeFile(CFURLRef url, Job& job) {
    struct Done { Job& j; ~Done() { j.finished = true; } } done{job};
    ExtAudioFileRef file = nullptr;
    if (ExtAudioFileOpenURL(url, &file)) return;
    struct Close { ExtAudioFileRef f; ~Close() { ExtAudioFileDispose(f); } } close{file};

    AudioStreamBasicDescription in = {}; UInt32 size = sizeof(in);
    if (ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &size, &in)) return;
    int ch = int(in.mChannelsPerFrame); double fs = in.mSampleRate;
    if (ch < 1 || ch > 64 || !(fs >= 8000)) return;
    AudioStreamBasicDescription want = {};
    want.mSampleRate = fs; want.mFormatID = kAudioFormatLinearPCM; want.mFormatFlags = kAudioFormatFlagsNativeFloatPacked;
    want.mBitsPerChannel = 32; want.mChannelsPerFrame = ch; want.mFramesPerPacket = 1;
    want.mBytesPerFrame = want.mBytesPerPacket = 4 * ch;
    if (ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, sizeof(want), &want)) return;
    SInt64 total = 0; size = sizeof(total);
    ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileLengthFrames, &size, &total);

    const int use = std::min(ch, 2);   // the first two channels
    const UInt32 chunk = 16384;
    std::vector<float> buf(size_t(chunk) * ch);
    KWeight k[2]; for (auto& x : k) x.setup(fs);
    double sum = 0; int count = 0; SInt64 pos = 0, next = SInt64(fs * SongMap::kBin);
    while (!job.cancel) {
        AudioBufferList l; l.mNumberBuffers = 1; l.mBuffers[0] = {UInt32(ch), UInt32(buf.size() * 4), buf.data()};
        UInt32 n = chunk;
        if (ExtAudioFileRead(file, &n, &l)) return;
        if (!n) { job.ok = !job.bins.empty(); break; }
        for (UInt32 i = 0; i < n; ++i) {
            for (int c = 0; c < use; ++c) {
                double x = buf[i * ch + c], y = k[c].run(std::isfinite(x) ? x : 0);
                sum += y * y / use;
            }
            ++count;
            if (++pos >= next) {
                job.bins.push_back(float(sum / count)); sum = 0; count = 0;
                next = SInt64(fs * SongMap::kBin * (job.bins.size() + 1));
            }
        }
        for (auto& x : k) x.settle();
        if (job.bins.size() >= size_t(SongMap::kBins)) { job.ok = true; break; }
        if (total > 0) job.progress = float(std::min(1.0, double(pos) / total));
    }
}
