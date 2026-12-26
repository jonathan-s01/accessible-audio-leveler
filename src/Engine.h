// Level Rider audio engine. No Apple dependencies, no allocation, no locks.
#pragma once
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <memory>

struct Biquad {
    double b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0, z1 = 0, z2 = 0;
    double run(double x) {
        double y = b0 * x + z1;
        z1 = b1 * x - a1 * y + z2;
        z2 = b2 * x - a2 * y;
        return y;
    }
    void clear() { z1 = z2 = 0; }
    void settle() { if (std::fabs(z1) < 1e-20) z1 = 0; if (std::fabs(z2) < 1e-20) z2 = 0; }
};

// Loudness weighting from ITU-R BS.1770, worked out for any sample rate.
struct KWeight {
    Biquad shelf, high;
    void setup(double fs) {
        double K = std::tan(M_PI * 1681.974450955533 / fs), Q = 0.7071752369554196;
        double Vh = std::pow(10.0, 3.999843853973347 / 20), Vb = std::pow(Vh, 0.4996667741545416);
        double a0 = 1 + K / Q + K * K;
        shelf = {(Vh + Vb * K / Q + K * K) / a0, 2 * (K * K - Vh) / a0,
                 (Vh - Vb * K / Q + K * K) / a0, 2 * (K * K - 1) / a0, (1 - K / Q + K * K) / a0};
        K = std::tan(M_PI * 38.13547087602444 / fs); Q = 0.5003270373238773;
        a0 = 1 + K / Q + K * K;
        high = {1, -2, 1, 2 * (K * K - 1) / a0, (1 - K / Q + K * K) / a0};
    }
    double run(double x) { return high.run(shelf.run(x)); }
    void clear() { shelf.clear(); high.clear(); }
    void settle() { shelf.settle(); high.settle(); }
};

// What the vocal level was at each moment of the song, filled in as it plays.
struct SongMap {
    static constexpr double kBin = 0.01;            // seconds
    static constexpr int kBins = 100 * 60 * 60 * 4; // four hours
    static constexpr int kSecs = kBins / 100 + 1;
    static constexpr float kNone = -1;
    std::unique_ptr<std::atomic<float>[]> power{new std::atomic<float>[kBins]};
    std::unique_ptr<std::atomic<float>[]> beats{new std::atomic<float>[kSecs]};   // song beat at each second
    std::atomic<int> end{0};                        // one past the last bin filled
    SongMap() { clear(); }
    void clearLevels() {
        for (int i = 0; i < kBins; ++i) power[i].store(kNone, std::memory_order_relaxed);
        end = 0;
    }
    void clear() {
        clearLevels();
        for (int i = 0; i < kSecs; ++i) beats[i] = NAN;
    }
    float at(int i) const { return i >= 0 && i < kBins ? power[i].load(std::memory_order_relaxed) : kNone; }
    void put(int i, float p) {
        if (i < 0 || i >= kBins) return;
        power[i].store(p, std::memory_order_relaxed);
        if (i >= end) end = i + 1;
    }
};

struct Settings {
    float target = -20, maxBoost = 6, maxCut = 6, attackMs = 150, releaseMs = 400, lookAheadMs = 0, ignoreBelow = -45;
    bool returnToZero = false;
    float music = 0;       // 0 to 1
    float output = 0;
    bool follow = false;   // use rideLevel instead of the detector
    float rideLevel = 0;
    bool learn = false;
};

class Engine {
public:
    static constexpr int kMaxChannels = 2;
    static constexpr int kStep = 32;   // samples between gain decisions

    std::atomic<float> level{-100}, ride{0};
    std::atomic<double> learnSum{0};
    std::atomic<int> learnBlocks{0};   // 100 ms blocks that held vocal
    std::atomic<bool> learnReset{false};
    std::atomic<bool> lookingAhead{false}, mismatched{false}, mapChanged{false};
    SongMap map;

    static double dB(double power) { return -0.691 + 10 * std::log10(power + 1e-12); }

    void setup(double sampleRate) { fs = sampleRate; reset(); }

    void reset() {
        for (auto& k : voc) { k.setup(fs); k.clear(); }
        for (auto& k : mus) { k.setup(fs); k.clear(); }
        fast = slow = mid = musFast = musLong = 0;
        acc = musAcc = 0; count = 0; gate = false; rideDb = 0; musSeen = 0;
        gain = goal = 1; first = true;
        learnAcc = 0; learnCount = 0;
        bin = -1; binAcc = 0; binCount = 0; mismatch = 0; lookingAhead = false;
        level = -100; ride = 0;
    }

    // Audio is changed in place. music may be null.
    // songTime is the position in seconds, or negative when stopped or unknown.
    void process(float* const* io, int channels, const float* const* music, int musicChannels,
                 int frames, const Settings& s, double songTime = -1) {
        if (first) { rideDb = s.follow ? s.rideLevel : 0; gain = goal = lin(rideDb + s.output); inc = 0; first = false; }
        if (learnReset.exchange(false)) { learnSum = 0; learnBlocks = 0; learnAcc = 0; learnCount = 0; }
        for (int i = 0; i < frames; ++i) {
            double p = 0;
            for (int c = 0; c < channels; ++c) {
                double x = io[c][i];
                if (!std::isfinite(x)) x = 0;
                double y = voc[c].run(x);
                p += y * y;
                io[c][i] = float(x * gain);
            }
            acc += p / channels;
            if (music) {
                double q = 0;
                for (int c = 0; c < musicChannels; ++c) {
                    double x = music[c][i];
                    double y = mus[c].run(std::isfinite(x) ? x : 0);
                    q += y * y;
                }
                musAcc += q / musicChannels;
            }
            gain += inc;
            if (++count == kStep) { count = 0; decide(s, music != nullptr, songTime < 0 ? -1 : songTime + i / fs); }
        }
    }

private:
    double fs = 48000;
    KWeight voc[kMaxChannels], mus[kMaxChannels];
    double fast = 0, mid = 0, slow = 0, musFast = 0, musLong = 0, acc = 0, musAcc = 0;
    double rideDb = 0, gain = 1, goal = 1, inc = 0, learnAcc = 0, musSeen = 0;
    int count = 0, learnCount = 0, bin = -1, binCount = 0;
    double binAcc = 0, mismatch = 0;
    bool gate = false, first = true;

    static double lin(double db) { return std::pow(10.0, db / 20); }
    double coef(double seconds) const { return 1 - std::exp(-kStep / (fs * seconds)); }

    // Remembers the level here, and checks that what was remembered still fits.
    void remember(double p, double t) {
        int b = t < 0 ? -1 : int(t / SongMap::kBin);
        if (b != bin) {
            if (bin >= 0 && binCount * kStep >= fs * SongMap::kBin * 0.5) {
                double now = binAcc / binCount; float old = map.at(bin);
                if (old >= 0) {
                    double d = std::fabs(std::max(dB(now), -60.0) - std::max(dB(old), -60.0));
                    mismatch += 0.05 * (d - mismatch);
                }
                map.put(bin, float(now));
            }
            bin = b; binAcc = 0; binCount = 0;
        }
        binAcc += p; ++binCount;
    }

    void decide(const Settings& s, bool haveMusic, double t) {
        double heard = acc / kStep, p = heard, m = musAcc / kStep;
        acc = musAcc = 0;
        for (auto& k : voc) k.settle();
        for (auto& k : mus) k.settle();
        double attack = std::clamp(double(s.attackMs), 5.0, 5000.0) / 1000;
        double release = std::clamp(double(s.releaseMs), 5.0, 5000.0) / 1000;

        // Look ahead: act on the level that is about to arrive. If the vocal was edited
        // and no longer matches, go by what is heard instead.
        remember(heard, t);
        if (mapChanged.exchange(false)) mismatch = 0;
        mismatched = mismatch >= 3;
        bool ahead = false;
        if (t >= 0 && s.lookAheadMs > 0 && mismatch < 3) {
            float next = map.at(int((t + s.lookAheadMs / 1000) / SongMap::kBin));
            if (next >= 0) { p = next; ahead = true; }
        }
        lookingAhead = ahead;

        fast += coef(0.03) * (p - fast);
        mid  += coef(std::clamp(std::min(attack, release) * 0.35, 0.02, 0.4)) * (p - mid);
        slow += coef(0.7) * (p - slow);
        double fastDb = dB(fast), midDb = dB(mid);
        level = float(midDb);

        // Vocal or pause? The tail of a word also counts as a pause, so it is not pumped up.
        gate = fastDb > (gate ? s.ignoreBelow - 3 : s.ignoreBelow) && fastDb > dB(slow) - 12;

        double shift = 0;
        if (haveMusic) {
            musFast += coef(0.4) * (m - musFast);
            if (dB(musFast) > -60) {
                // Average the music so far, up to about the last 15 seconds.
                musSeen = std::min(15.0, musSeen + kStep / fs);
                musLong += coef(std::max(0.4, musSeen)) * (m - musLong);
                shift = s.music * std::clamp(dB(musFast) - dB(musLong), -6.0, 6.0);
            }
        }

        if (s.follow) {
            rideDb += coef(0.01) * (s.rideLevel - rideDb);
        } else if (gate) {
            double want = std::clamp(s.target + shift - midDb, -double(s.maxCut), double(s.maxBoost));
            rideDb += coef((want < rideDb ? attack : release) * 0.5) * (want - rideDb);
        } else if (s.returnToZero) {
            rideDb += coef(std::max(0.3, release * 1.5)) * (0 - rideDb);
        }
        // Narrowing the limits takes effect even while holding.
        if (!s.follow) {
            double lim = std::clamp(rideDb, -double(s.maxCut), double(s.maxBoost));
            rideDb += coef(0.05) * (lim - rideDb);
        }
        ride = float(rideDb);
        gain = goal;
        goal = lin(rideDb + s.output);
        inc = (goal - gain) / kStep;

        if (s.learn) {
            learnAcc += heard;
            if (++learnCount >= int(fs * 0.1 / kStep)) {
                double d = dB(learnAcc / learnCount);
                if (d > s.ignoreBelow) { learnSum = learnSum + d; learnBlocks = learnBlocks + 1; }
                learnAcc = 0; learnCount = 0;
            }
        }
    }
};

struct Found { bool ok = false; double seconds = 0, db = 0; };

// The loudest 0.4 seconds.
inline Found findHighest(const SongMap& m) {
    const int w = 40, end = m.end; Found best; double sum = 0;
    for (int i = 0; i < end; ++i) {
        sum += std::max(0.f, m.at(i));
        if (i >= w) sum -= std::max(0.f, m.at(i - w));
        double d = Engine::dB(sum / w);
        if (i + 1 >= std::min(w, end) && d > -70 && (!best.ok || d > best.db + 0.01)) best = {true, std::max(0, i + 1 - w) * SongMap::kBin, d};
    }
    return best;
}

// The quietest second of singing above the floor. The track is first split into phrases,
// and phrase edges are trimmed, so a fade into silence is not mistaken for a quiet part.
inline Found findLowest(const SongMap& m, double floorDb) {
    const int end = m.end, gap = 30, shortest = 30, trim = 10, window = 100, hop = 5;
    Found best;
    auto loud = [&](int i) { float p = m.at(i); return p >= 0 && Engine::dB(p) > floorDb; };
    auto phrase = [&](int a, int b) {   // from a up to b
        if (b - a < shortest) return;
        a += trim; b -= trim;
        int w = std::min(window, b - a);
        for (int s = a; s + w <= b; s += hop) {
            double sum = 0; int n = 0;
            for (int i = s; i < s + w; ++i) if (loud(i)) { sum += m.at(i); ++n; }
            if (n * 2 < w) continue;
            double d = Engine::dB(sum / n);
            if (!best.ok || d < best.db - 0.01) best = {true, s * SongMap::kBin, d};
        }
    };
    int start = -1, last = -1;
    for (int i = 0; i < end; ++i) {
        if (!loud(i)) continue;
        if (start >= 0 && i - last > gap) { phrase(start, last + 1); start = i; }
        if (start < 0) start = i;
        last = i;
    }
    if (start >= 0) phrase(start, last + 1);
    return best;
}
