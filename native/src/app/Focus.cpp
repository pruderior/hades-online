// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "app/Focus.h"

#include "Log.h"

namespace ho::app {

namespace {

bool gSession = false; // Lua: session Connected (or offline test)
bool gHooked = false;
std::function<bool()> gProbe;
bool gLastProbe = false;
std::function<int()> gReader;
FocusStats gStats;

// What the last frame looked like, for change logging.
int gLastWindow = -2;
bool gLastSession = false;
uint64_t gSpellStartMs = 0;
uint64_t gSpellFrames = 0;

} // namespace

void SetSessionActive(bool on, const std::string &why) {
    if (on != gSession)
        Logf("[focus] online session %s (%s): the game %s while its window is in the background", on ? "active" : "over",
             why.c_str(), on ? "keeps running" : "pauses as shipped");
    gSession = on;
    gStats.session = on;
}

bool LuaSessionActive() { return gSession; }

void SetConnectionProbe(std::function<bool()> probe) { gProbe = std::move(probe); }

bool SessionActive() {
    const bool conn = gProbe ? gProbe() : false;
    if (conn != gLastProbe) {
        gLastProbe = conn;
        Logf("[focus] session slot %s a transport-level connection%s", conn ? "has" : "no longer has",
             conn ? (gSession ? "" : " (Lua session not Connected yet): the game keeps running under the pause menu and "
                                     "in the background so the handshake and the save transfer go on")
                  : (gSession ? "" : ": pause menu and background behave as shipped again"));
    }
    return gSession || conn;
}

void SetWindowActiveReader(std::function<int()> reader) { gReader = std::move(reader); }

int WindowActive() { return gReader ? gReader() : -1; }

bool RunInBackground() { return SessionActive() && WindowActive() == 0; }

void NoteFrame(int windowActive, bool ranInBackground, uint64_t nowMs) {
    const bool gSessionNow = SessionActive();
    gStats.window = windowActive;
    if (ranInBackground) {
        ++gStats.backgroundFrames;
        ++gSpellFrames;
    }
    if (windowActive == gLastWindow && gSessionNow == gLastSession)
        return;
    const bool wasInactive = gLastWindow == 0;
    if (windowActive == 0 && !wasInactive) {
        gSpellStartMs = nowMs;
        gSpellFrames = ranInBackground ? 1 : 0;
        if (gSessionNow) {
            ++gStats.backgroundSpells;
            Logf("[focus] window inactive: online session active, the game keeps running in the background (local "
                 "input neutral; the engine pauses audio as shipped)");
        } else {
            ++gStats.pausedSpells;
            Logf("[focus] window inactive: no online session, the game pauses as shipped");
        }
    } else if (windowActive == 0 && gSessionNow != gLastSession) {
        Logf("[focus] window still inactive; session %s: the game %s", gSessionNow ? "active" : "over",
             gSessionNow ? "runs on in the background" : "pauses as shipped from now on");
        if (gSessionNow)
            ++gStats.backgroundSpells;
    } else if (windowActive != 0 && wasInactive) {
        Logf("[focus] window active again after %llu ms in the background (%llu frames simulated meanwhile)",
             static_cast<unsigned long long>(nowMs - gSpellStartMs), static_cast<unsigned long long>(gSpellFrames));
    }
    gLastWindow = windowActive;
    gLastSession = gSessionNow;
}

namespace {
bool gPauseOpen = false;      // a pause screen was on the stack last frame
bool gPauseInSession = false; // ... and a session existed (world kept running)
bool gPauseForced = false;    // we set the world running during this pause
uint64_t gPauseStartMs = 0;
uint64_t gPauseSpellFrames = 0;
} // namespace

PauseAction NotePauseFrame(bool pauseScreen, bool worldRunning, bool worldLoaded, uint64_t nowMs) {
    const bool gSessionNow = SessionActive();
    if (!pauseScreen) {
        if (gPauseOpen) {
            if (gPauseInSession || gPauseForced)
                Logf("[focus] pause menu closed after %llu ms: the world ran %llu frames under it (decision 19)",
                     static_cast<unsigned long long>(nowMs - gPauseStartMs),
                     static_cast<unsigned long long>(gPauseSpellFrames));
            else
                Logf("[focus] pause menu closed (no session: the game was paused as shipped)");
        }
        gPauseOpen = gPauseInSession = gPauseForced = false;
        gStats.paused = false;
        return PauseAction::None;
    }
    const bool opened = !gPauseOpen;
    gPauseOpen = true;
    if (opened) {
        gPauseStartMs = nowMs;
        gPauseSpellFrames = 0;
        if (gSessionNow) {
            ++gStats.pauseSpells;
            Logf("[focus] pause menu opened during an online session: the world keeps running and the session keeps "
                 "sending; local input is neutral while it is open (decision 19)");
        } else {
            ++gStats.pauseShipped;
            Logf("[focus] pause menu opened without an online session: the game pauses as shipped");
        }
    }
    if (gSessionNow) {
        if (!gPauseInSession && !opened)
            Logf("[focus] session active while the pause menu is open: the world runs again from now on");
        gPauseInSession = true;
        gStats.paused = true;
        ++gStats.pauseFrames;
        ++gPauseSpellFrames;
        if (!worldRunning && worldLoaded) {
            gPauseForced = true;
            ++gStats.pauseResumes;
            return PauseAction::KeepRunning;
        }
        return PauseAction::None;
    }
    // no session
    if (gPauseInSession)
        Logf("[focus] session over while the pause menu is open: the game pauses as shipped from now on");
    gPauseInSession = false;
    gStats.paused = false;
    if (gPauseForced && worldRunning) {
        gPauseForced = false;
        return PauseAction::StopShipped;
    }
    return PauseAction::None;
}

bool PausedInSession() { return SessionActive() && gPauseInSession; }

bool ShouldBlockWorldStop() {
    if (!PausedInSession())
        return false;
    ++gStats.pauseStopsBlocked;
    return true;
}

FocusStats GetStats() {
    FocusStats s = gStats;
    s.session = SessionActive();
    s.hooked = gHooked;
    s.window = WindowActive();
    return s;
}

void SetHooked(bool hooked) { gHooked = hooked; }

void CountNeutralFrame() { ++gStats.neutralFrames; }

void ResetForTest() {
    gSession = false;
    gProbe = nullptr;
    gLastProbe = false;
    gHooked = false;
    gReader = nullptr;
    gStats = {};
    gLastWindow = -2;
    gLastSession = false;
    gSpellStartMs = 0;
    gSpellFrames = 0;
    gPauseOpen = gPauseInSession = gPauseForced = false;
    gPauseStartMs = gPauseSpellFrames = 0;
}

} // namespace ho::app
