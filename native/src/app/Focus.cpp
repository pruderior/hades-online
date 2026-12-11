// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "app/Focus.h"

#include "Log.h"

namespace ho::app {

namespace {

bool gSession = false;
bool gHooked = false;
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

bool SessionActive() { return gSession; }

void SetWindowActiveReader(std::function<int()> reader) { gReader = std::move(reader); }

int WindowActive() { return gReader ? gReader() : -1; }

bool RunInBackground() { return gSession && WindowActive() == 0; }

void NoteFrame(int windowActive, bool ranInBackground, uint64_t nowMs) {
    gStats.window = windowActive;
    if (ranInBackground) {
        ++gStats.backgroundFrames;
        ++gSpellFrames;
    }
    if (windowActive == gLastWindow && gSession == gLastSession)
        return;
    const bool wasInactive = gLastWindow == 0;
    if (windowActive == 0 && !wasInactive) {
        gSpellStartMs = nowMs;
        gSpellFrames = ranInBackground ? 1 : 0;
        if (gSession) {
            ++gStats.backgroundSpells;
            Logf("[focus] window inactive: online session active, the game keeps running in the background (local "
                 "input neutral; the engine pauses audio as shipped)");
        } else {
            ++gStats.pausedSpells;
            Logf("[focus] window inactive: no online session, the game pauses as shipped");
        }
    } else if (windowActive == 0 && gSession != gLastSession) {
        Logf("[focus] window still inactive; session %s: the game %s", gSession ? "active" : "over",
             gSession ? "runs on in the background" : "pauses as shipped from now on");
        if (gSession)
            ++gStats.backgroundSpells;
    } else if (windowActive != 0 && wasInactive) {
        Logf("[focus] window active again after %llu ms in the background (%llu frames simulated meanwhile)",
             static_cast<unsigned long long>(nowMs - gSpellStartMs), static_cast<unsigned long long>(gSpellFrames));
    }
    gLastWindow = windowActive;
    gLastSession = gSession;
}

FocusStats GetStats() {
    FocusStats s = gStats;
    s.session = gSession;
    s.hooked = gHooked;
    s.window = WindowActive();
    return s;
}

void SetHooked(bool hooked) { gHooked = hooked; }

void CountNeutralFrame() { ++gStats.neutralFrames; }

void ResetForTest() {
    gSession = false;
    gHooked = false;
    gReader = nullptr;
    gStats = {};
    gLastWindow = -2;
    gLastSession = false;
    gSpellStartMs = 0;
    gSpellFrames = 0;
}

} // namespace ho::app
