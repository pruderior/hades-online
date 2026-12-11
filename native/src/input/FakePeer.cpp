// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "input/FakePeer.h"

#include <windows.h>

#include <atomic>
#include <cmath>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <thread>

#include "Log.h"
#include "input/Clock.h"
#include "input/VirtualPad.h"
#include "net/Slots.h"

namespace ho::input {

namespace {

constexpr double kPi = 3.14159265358979;

struct Peer {
    FakePeerConfig cfg;
    std::thread thread;
    std::atomic<bool> stop{false};
    std::atomic<bool> dead{false};
    std::atomic<uint64_t> frames{0}, packets{0}, taps{0};
    std::mutex tapMutex;
    std::deque<std::pair<uint64_t, double>> recentTaps; // { tap number, sender time }
};

std::mutex gMutex;
std::map<uint8_t, std::unique_ptr<Peer>> gPeers;

void MoveVector(const FakePeerConfig &c, double tMs, float &x, float &y) {
    const double u = std::fmod(tMs / c.periodMs + c.phase, 1.0);
    const double a = 2 * kPi * u;
    if (c.pattern == "line") {
        x = u < 0.5 ? 1.0f : -1.0f;
        y = 0;
    } else if (c.pattern == "eight") {
        // derivative of a lemniscate-like path: (sin a, sin 2a / 2)
        const double dx = std::cos(a), dy = std::cos(2 * a);
        const double len = std::sqrt(dx * dx + dy * dy);
        x = len > 1e-6 ? static_cast<float>(dx / len) : 0.0f;
        y = len > 1e-6 ? static_cast<float>(dy / len) : 0.0f;
    } else if (c.pattern == "still") {
        x = y = 0;
    } else { // circle, counter-clockwise: velocity of (cos a, sin a)
        x = static_cast<float>(-std::sin(a));
        y = static_cast<float>(std::cos(a));
    }
}

void Run(Peer *p) {
    const FakePeerConfig c = p->cfg;
    const double step = 1000.0 / (c.hz > 1 ? c.hz : 1);
    HANDLE timer = CreateWaitableTimerExW(nullptr, nullptr, 0x00000002 /* CREATE_WAITABLE_TIMER_HIGH_RESOLUTION */,
                                          TIMER_ALL_ACCESS);
    const double t0 = NowMs();
    double next = t0;
    double lastTap = t0 - (c.tapEveryMs > 0 ? c.tapEveryMs : 0);
    uint32_t seq = 0;
    Frame hist[kRedundancy]{};
    int count = 0;
    float lastFacing = static_cast<float>(c.phase * 2 * kPi);
    while (!p->stop) {
        double now = NowMs();
        while (next <= now && !p->stop) {
            Frame f;
            f.seq = ++seq;
            f.timeMs = static_cast<uint32_t>(static_cast<int64_t>(next));
            const bool dead = p->dead;
            if (!dead) {
                MoveVector(c, next - t0, f.moveX, f.moveY);
                f.moveX *= static_cast<float>(c.stick);
                f.moveY *= static_cast<float>(c.stick);
                if (f.moveX != 0 || f.moveY != 0)
                    lastFacing = WrapAngle(std::atan2(f.moveY, f.moveX));
                if (c.tapEveryMs > 0 && next - lastTap >= c.tapEveryMs) {
                    lastTap = next;
                    f.buttons = ButtonBit(c.tapButton); // the press frame
                    {
                        std::lock_guard tl(p->tapMutex);
                        p->recentTaps.emplace_back(p->taps + 1, static_cast<double>(f.timeMs));
                        while (p->recentTaps.size() > 32)
                            p->recentTaps.pop_front();
                    }
                    ++p->taps;
                } else if (c.tapEveryMs > 0 && c.tapHoldMs > 0 && next - lastTap < c.tapHoldMs) {
                    f.buttons = ButtonBit(c.tapButton); // still held
                }
            }
            f.facing = lastFacing;
            f.flags = kFlagFacing;
            for (int i = kRedundancy - 1; i > 0; --i)
                hist[i] = hist[i - 1];
            hist[0] = f;
            if (count < kRedundancy)
                ++count;
            ++p->frames;
            if (auto *t = net::FindSlotTransport(c.slot); t && t->GetState() == net::TransportState::Connected &&
                                                            t->Send(net::kAllPeers, net::kChannelUnreliable, false,
                                                                    EncodePacket(c.playerId, hist, count)))
                ++p->packets;
            next += step;
            if (now - next > 1000) // we were not scheduled for a second: do not send a backlog
                next = now;
        }
        const double wait = next - NowMs();
        if (wait > 0) {
            if (timer) {
                LARGE_INTEGER due;
                due.QuadPart = -static_cast<LONGLONG>(wait * 10000.0); // 100 ns units, relative
                if (SetWaitableTimer(timer, &due, 0, nullptr, nullptr, FALSE))
                    WaitForSingleObject(timer, 50);
                else
                    Sleep(1);
            } else {
                Sleep(wait >= 2 ? 1 : 0);
            }
        }
    }
    if (timer)
        CloseHandle(timer);
}

} // namespace

bool StartFakePeer(const FakePeerConfig &cfg, std::string &error) {
    if (!net::ValidSlot(cfg.slot) || cfg.playerId == 0 || cfg.hz < 1 || cfg.hz > 1000 || cfg.periodMs < 100) {
        error = "bad fake peer config";
        return false;
    }
    StopFakePeer(cfg.playerId);
    auto p = std::make_unique<Peer>();
    p->cfg = cfg;
    Peer *raw = p.get();
    {
        std::lock_guard lock(gMutex);
        gPeers[cfg.playerId] = std::move(p);
    }
    raw->thread = std::thread([raw] { Run(raw); });
    Logf("[fake] player %u: input stream at %.0f Hz on slot %d (%s, period %.0f ms, taps every %.0f ms held %.0f ms "
         "(0 = one frame), button %d)",
         cfg.playerId, cfg.hz, cfg.slot, cfg.pattern.c_str(), cfg.periodMs, cfg.tapEveryMs, cfg.tapHoldMs, cfg.tapButton);
    return true;
}

void StopFakePeer(uint8_t playerId) {
    std::unique_ptr<Peer> p;
    {
        std::lock_guard lock(gMutex);
        auto it = gPeers.find(playerId);
        if (it == gPeers.end())
            return;
        p = std::move(it->second);
        gPeers.erase(it);
    }
    p->stop = true;
    if (p->thread.joinable())
        p->thread.join();
    Logf("[fake] player %u: input stream stopped (%llu frames, %llu packets, %llu taps)", playerId,
         static_cast<unsigned long long>(p->frames.load()), static_cast<unsigned long long>(p->packets.load()),
         static_cast<unsigned long long>(p->taps.load()));
}

void StopAllFakePeers() {
    std::vector<uint8_t> ids;
    {
        std::lock_guard lock(gMutex);
        for (auto &[id, p] : gPeers)
            ids.push_back(id);
    }
    for (uint8_t id : ids)
        StopFakePeer(id);
}

void SetFakePeerDead(uint8_t playerId, bool dead) {
    std::lock_guard lock(gMutex);
    auto it = gPeers.find(playerId);
    if (it != gPeers.end())
        it->second->dead = dead;
}

std::vector<FakePeerStats> GetFakePeerStats() {
    std::vector<FakePeerStats> out;
    std::lock_guard lock(gMutex);
    for (auto &[id, p] : gPeers) {
        FakePeerStats s;
        s.playerId = id;
        s.slot = p->cfg.slot;
        s.hz = p->cfg.hz;
        s.frames = p->frames;
        s.packets = p->packets;
        s.taps = p->taps;
        {
            std::lock_guard tl(p->tapMutex);
            s.recentTaps.assign(p->recentTaps.begin(), p->recentTaps.end());
        }
        s.dead = p->dead;
        s.running = !p->stop;
        out.push_back(s);
    }
    return out;
}

} // namespace ho::input
