// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// "Multiplayer settings" button in the ESC pause menu (see PauseMenuButton.h).
//
// Borrowed from upstream HadesMainMenuAPI (MIT, Uladzislau "TheNormalnij"
// Nikalayevich, https://github.com/TheNormalnij/HadesMainMenuAPI; see NOTICE),
// module/src/MainMenuHandler.cpp + HookedClassFactory.h + interface/*.h:
//   * the approach: a post hook on the screen's engine constructor that adds a
//     GUIComponentButton built from the Exit button's ComponentData, puts it
//     where Exit was and moves Exit one row down;
//   * the engine-object lifetime rule: the button is allocated with the
//     engine's own allocator (the engine's imported _aligned_malloc, the
//     "__imp__aligned_malloc" symbol upstream resolves), constructed with the
//     engine constructor sgg::GUIComponentButton::GUIComponentButton(MenuScreen*)
//     and pushed into MenuScreen::mComponents with the engine's own
//     vector<T*> push (the "eastl::stack<IUndoRedoRecord*>::push" symbol
//     upstream uses). From then on the screen owns it and frees it with its
//     other components; HadesOnline never frees or keeps engine objects.
//   * the click callback is an eastl::function<void()> appended to the button's
//     GUIAction mOnActivated (upstream: GUIAction::AddCallBack).
// HadesOnline differences: no EASTL in our build (same as the coop port's
// EastlVector.h), so the engine containers are touched only through engine
// functions (the vector push, eastl::string::assign, the function-vector
// emplace_back) and the few member offsets below, each checked against the
// engine PDB type info (EngineWin64s.pdb) and against the engine's own code
// (sgg::ShellScreen::CreateOptionButton builds a button the same way); the
// button is set up with sgg::ComponentData::SetupComponent (what MenuScreen::
// Load uses for every sjson component) instead of upstream's Load + manual font
// and colour; the Exit button is found by its sjson name via
// sgg::MenuScreen::FindComponentWithData and cross-checked against
// PauseScreen::mExitButton; Detours instead of upstream's FunctionHook.
#include "menu/PauseMenuButton.h"

#include "lua/LuaApi.h"

#include <windows.h>

#include <detours.h>

#include <cstring>
#include <initializer_list>
#include <string>
#include <vector>

#include "Log.h"

namespace ho::menu {

namespace {

// ---------------------------------------------------------------- engine layout
// Offsets from EngineWin64s.pdb (tools/pdbsurvey) and confirmed in the engine
// code (CreateOptionButton, PauseScreen::PauseScreen, GUIAction::operator(),
// GUIComponentButton::UseDefaultText / Load / SetLocation).
constexpr size_t kButtonSize = 0xA88;      // sizeof(sgg::GUIComponentButton)
constexpr size_t kButtonAlign = 8;         // engine: _aligned_malloc(0xA88, 8)
constexpr size_t kScreenContainer = 0x60;  // sgg::MenuScreen -> sgg::IGUIComponentContainer base
constexpr size_t kScreenComponents = 0x148; // sgg::MenuScreen::mComponents (eastl::vector<GUIComponent*>)
constexpr size_t kPauseExitButton = 0x4E0; // sgg::PauseScreen::mExitButton (cross-check only)
constexpr size_t kCompLocation = 0x10;     // sgg::GUIComponent::mLocation (Vectormath::Vector2)
constexpr size_t kCompData = 0x88;         // sgg::GUIComponent::mData (sgg::ComponentData)
constexpr size_t kCompOnActivated = 0x890; // sgg::GUIComponent::mOnActivated (sgg::GUIAction)
constexpr size_t kDataName = 0x8;          // sgg::ComponentData::mName
constexpr size_t kDataDef = 0x20;          // sgg::ComponentData::mDef
constexpr size_t kDefHelpTextId = 0x368;   // sgg::ComponentDataDef::mHelpTextId
constexpr size_t kVtblSetLocation = 0x178; // GUIComponent vtable: SetLocation(const Vector2&) (engine calls [vtbl+178h])

constexpr const char *kButtonText = "Multiplayer settings";
constexpr const char *kButtonDataName = "MultiplayerSettingsButton"; // not "ExitButton": FindComponentWithData finds the real Exit

struct Vec2 {
    float x, y;
};

// Read-only view of a short eastl::basic_string<char, allocator_forge> in its
// SSO form (23 chars + "remaining size" byte, heap bit clear): only passed by
// const reference to engine lookups, never stored or freed by the engine.
struct SsoString {
    char data[23];
    signed char remaining;
};
static_assert(sizeof(SsoString) == 0x18, "eastl::string layout");

SsoString Sso(const char *s) {
    SsoString r{};
    size_t n = std::strlen(s);
    if (n > 23)
        n = 23;
    std::memcpy(r.data, s, n);
    r.remaining = static_cast<signed char>(23 - n);
    return r;
}

// eastl::function<void()> as the engine lays it out (PDB: sizeof 0x20; engine
// GUIAction::operator() calls [fn+18h] with rcx = fn; the vector copy calls
// [fn+10h](to, from, 1 = MGROPS_COPY_FUNCTOR)).
struct EngineVoidFunction {
    alignas(8) unsigned char storage[16];
    void *(*manager)(void *to, void *from, int op);
    void (*invoker)(const void *storage);
};
static_assert(sizeof(EngineVoidFunction) == 0x20, "eastl::function<void()> layout");

using PauseCtorFn = void *(__fastcall *)(void *self, void *screenManager, void *name);
using AlignedMallocFn = void *(__cdecl *)(size_t size, size_t alignment);
using ButtonCtorFn = void *(__fastcall *)(void *mem, void *screen);
using SetParentFn = void(__fastcall *)(void *component, void *container);
using PushPtrFn = void(__fastcall *)(void *vector, void **value);
using FindFn = void *(__fastcall *)(void *screen, const SsoString *name);
using SetupFn = void(__fastcall *)(void *component, void *data);
using AssignFn = void *(__fastcall *)(void *str, const char *first, const char *last);
using SetDisplayNameFn = void(__fastcall *)(void *button, const char *text);
using EmplaceFn = void *(__fastcall *)(void *vector, const EngineVoidFunction *fn);
using SetLocationFn = void(__fastcall *)(void *component, const Vec2 *location);

PauseCtorFn oPauseCtor = nullptr;
AlignedMallocFn gAlignedMalloc = nullptr;
ButtonCtorFn gButtonCtor = nullptr;
SetParentFn gSetParent = nullptr;
PushPtrFn gPushPtr = nullptr;
FindFn gFind = nullptr;
SetupFn gSetup = nullptr;
AssignFn gAssign = nullptr;
SetDisplayNameFn gSetDisplayName = nullptr;
EmplaceFn gEmplaceFunction = nullptr;
uintptr_t gButtonVtbl = 0;  // optional checks
uintptr_t gTextBoxVtbl = 0; // optional checks
LuaStateGetter gGetLua = nullptr;
unsigned gScreens = 0;

uint8_t *At(void *base, size_t off) { return static_cast<uint8_t *>(base) + off; }
uintptr_t Vptr(void *obj) { return *reinterpret_cast<uintptr_t *>(obj); }
Vec2 Location(void *component) { return *reinterpret_cast<Vec2 *>(At(component, kCompLocation)); }

void SetLocation(void *component, Vec2 v) {
    auto fn = *reinterpret_cast<SetLocationFn *>(Vptr(component) + kVtblSetLocation);
    fn(component, &v);
}

void Assign(void *str, const char *text) { gAssign(str, text, text + std::strlen(text)); }

// Pushes _G[name] with raw access (no metamethods, so no Lua error can unwind
// through our frames).
void PushRawGlobal(lua_State *L, const char *name) {
    lua_rawgeti(L, LUA_REGISTRYINDEX, LUA_RIDX_GLOBALS);
    lua_pushstring(L, name);
    lua_rawget(L, -2);
    lua_remove(L, -2);
}

// ------------------------------------------------------------------ click
// 0.6.7 in-game finding: a Lua screen opened over the still-open pause screen
// crashed the game. So the click first closes the pause screen exactly like its
// own Resume button: the engine's Resume callback (PauseScreen ctor, invoker at
// EngineWin64s+0x12DBE0) is `mov rcx,[storage]; mov rax,[rcx]; jmp [rax+40h]`,
// i.e. the virtual GameScreen::ExitScreen (sgg::PauseScreen::ExitScreen: audio
// cues, then MenuScreen::ExitScreen, which only starts the transition off; the
// screen manager removes and frees the screen later). After that call the screen
// pointer is not used again here.
using ExitScreenFn = void(__fastcall *)(void *screen);
constexpr size_t kVtblExitScreen = 0x40; // GameScreen vtable: ExitScreen

void OnClick(void *screen) {
    if (screen) {
        auto exitScreen = *reinterpret_cast<ExitScreenFn *>(Vptr(screen) + kVtblExitScreen);
        exitScreen(screen); // like Resume; `screen` is not touched after this
        screen = nullptr;
    }
    lua_State *L = gGetLua ? gGetLua() : nullptr;
    if (!L) {
        Logf("[pause] Multiplayer settings clicked, but the game's Lua state is not available here: ignored");
        return;
    }
    if (!lua_checkstack(L, 4)) {
        Logf("[pause] Multiplayer settings clicked: Lua stack full, ignored");
        return;
    }
    const int top = lua_gettop(L);
    PushRawGlobal(L, "OnlinePauseMenuSettings");
    if (lua_type(L, -1) != LUA_TFUNCTION) {
        Logf("[pause] Multiplayer settings clicked, but OnlinePauseMenuSettings is not a Lua function (%s)",
             lua_typename(L, lua_type(L, -1)));
    } else if (lua_pcall(L, 0, 0, 0) != LUA_OK) {
        const char *msg = lua_tostring(L, -1);
        Logf("[pause] OnlinePauseMenuSettings() error: %s", msg ? msg : "?");
    } else {
        Logf("[pause] Multiplayer settings clicked: pause screen closed (ExitScreen), OnlinePauseMenuSettings() "
             "called");
    }
    lua_settop(L, top);
}

// The functor holds one pointer (the PauseScreen, owner of the button and so of
// this function object), like the engine's own Resume lambda: copy/move copy
// that pointer, destroy does nothing (same as the engine's manager). Both
// functions live in HadesOnline.dll, which is never unloaded while the game
// runs, so the engine may keep and copy the function object.
void *ClickManager(void *to, void *from, int op) {
    if ((op == 1 || op == 2) && to && from) // MGROPS_COPY_FUNCTOR / MGROPS_MOVE_FUNCTOR
        *static_cast<void **>(to) = *static_cast<void **>(from);
    return nullptr;
}
void ClickInvoker(const void *storage) { OnClick(*static_cast<void *const *>(storage)); }

// ------------------------------------------------------------------ build
void AddButton(void *screen) {
    const unsigned n = ++gScreens;
    lua_State *L = gGetLua ? gGetLua() : nullptr;
    if (!L) {
        Logf("[pause] pause menu #%u: Multiplayer settings button not added (the game's Lua state is not available "
             "on this thread)",
             n);
        return;
    }
    bool enabled = false;
    if (lua_checkstack(L, 3)) {
        const int top = lua_gettop(L);
        PushRawGlobal(L, "OnlinePauseMenuEnabled");
        enabled = lua_toboolean(L, -1) != 0;
        lua_settop(L, top);
    }
    if (!enabled) {
        Logf("[pause] pause menu #%u: Multiplayer settings button not added (OnlinePauseMenuEnabled is not true)", n);
        return;
    }

    // Find the buttons by their sjson names (GUI/PauseScreen.sjson); the PDB
    // member PauseScreen::mExitButton (+0x4E0) is only a cross-check.
    const SsoString exitName = Sso("ExitButton"), giveUpName = Sso("GiveUpButton"),
                    hintName = Sso("LastSaveTimeHint");
    void *exitBtn = gFind(screen, &exitName);
    void *exitMember = *reinterpret_cast<void **>(At(screen, kPauseExitButton));
    if (!exitBtn || exitBtn != exitMember) {
        Logf("[pause] pause menu #%u: Multiplayer settings button not added (ExitButton by name %p, "
             "PauseScreen::mExitButton +0x%zX %p: %s)",
             n, exitBtn, kPauseExitButton, exitMember, exitBtn ? "mismatch" : "not found");
        return;
    }
    if (gButtonVtbl && Vptr(exitBtn) != gButtonVtbl) {
        Logf("[pause] pause menu #%u: Multiplayer settings button not added (ExitButton is not a GUIComponentButton)",
             n);
        return;
    }
    void *giveUp = gFind(screen, &giveUpName);
    void *hint = gFind(screen, &hintName);
    if (hint && gTextBoxVtbl && Vptr(hint) != gTextBoxVtbl)
        hint = nullptr;

    const Vec2 exitPos = Location(exitBtn);
    float row = 60.0f; // sjson: ExitButton OffsetY = 60 from GiveUpButton
    if (giveUp) {
        const float d = exitPos.y - Location(giveUp).y;
        if (d >= 20.0f && d <= 150.0f)
            row = d;
    }

    // Engine allocator + engine constructor (CreateOptionButton does the same),
    // then the screen owns the button (pushed into mComponents right away).
    void *mem = gAlignedMalloc(kButtonSize, kButtonAlign);
    if (!mem) {
        Logf("[pause] pause menu #%u: Multiplayer settings button not added (engine allocation failed)", n);
        return;
    }
    void *btn = gButtonCtor(mem, screen);
    gSetParent(btn, At(screen, kScreenContainer));
    void *pushed = btn;
    gPushPtr(At(screen, kScreenComponents), &pushed);

    // Same sjson data as Exit (font, colours, sounds, size), then our own name
    // and text. HelpTextId = the literal text: the engine looks the id up in its
    // text data and shows the id itself when it is not found (SetDisplayName),
    // so a later re-read of the default text also shows "Multiplayer settings".
    gSetup(btn, At(exitBtn, kCompData));
    Assign(At(btn, kCompData + kDataName), kButtonDataName);
    Assign(At(btn, kCompData + kDataDef + kDefHelpTextId), kButtonText);
    gSetDisplayName(btn, kButtonText);

    EngineVoidFunction fn{};
    std::memcpy(fn.storage, &screen, sizeof(screen)); // the PauseScreen, closed on click
    fn.manager = &ClickManager;
    fn.invoker = &ClickInvoker;
    gEmplaceFunction(At(btn, kCompOnActivated), &fn); // engine copies it into the GUIAction's vector

    // New button on the Exit row; Exit and the last-save hint one row down.
    SetLocation(btn, exitPos);
    SetLocation(exitBtn, Vec2{exitPos.x, exitPos.y + row});
    if (hint) {
        const Vec2 h = Location(hint);
        SetLocation(hint, Vec2{h.x, h.y + row});
    }

    // Selection order (VerticalCycle): put the new button just before Exit.
    auto **begin = *reinterpret_cast<void ***>(At(screen, kScreenComponents));
    auto **end = *reinterpret_cast<void ***>(At(screen, kScreenComponents + 8));
    size_t iBtn = SIZE_MAX, iExit = SIZE_MAX;
    for (size_t i = 0; begin + i < end; ++i) {
        if (begin[i] == btn)
            iBtn = i;
        if (begin[i] == exitBtn && iExit == SIZE_MAX)
            iExit = i;
    }
    if (iBtn != SIZE_MAX && iExit != SIZE_MAX && iExit < iBtn) {
        for (size_t k = iBtn; k > iExit; --k)
            begin[k] = begin[k - 1];
        begin[iExit] = btn;
    }

    Logf("[pause] pause menu #%u: Multiplayer settings button added (at %.0f,%.0f; Exit moved %.0f px down to "
         "y=%.0f; last-save hint %s; component order %zu -> %zu)",
         n, exitPos.x, exitPos.y, row, exitPos.y + row, hint ? "moved too" : "not found", iBtn, iExit);
}

void SafeAddButton(void *screen) {
    __try {
        AddButton(screen);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        Logf("[pause] pause menu: exception 0x%08lX while adding the Multiplayer settings button (the pause menu "
             "may be incomplete)",
             GetExceptionCode());
    }
}

void *__fastcall HPauseScreenCtor(void *self, void *screenManager, void *name) {
    void *r = oPauseCtor(self, screenManager, name);
    SafeAddButton(self);
    return r;
}

} // namespace

bool InstallPauseMenuButton(uint64_t (*resolve)(const char *), LuaStateGetter getLuaState) {
    gGetLua = getLuaState;
    std::vector<std::string> missing;
    // Decorated names first (exact overload), then the undecorated name where
    // it is unambiguous.
    auto get = [&](std::initializer_list<const char *> names) -> uint64_t {
        for (const char *nm : names) {
            if (const uint64_t a = resolve(nm))
                return a;
        }
        missing.emplace_back(*names.begin());
        return 0;
    };

    oPauseCtor = reinterpret_cast<PauseCtorFn>(get({"sgg::PauseScreen::PauseScreen"}));
    if (const uint64_t imp = resolve("__imp__aligned_malloc")) {
        gAlignedMalloc = *reinterpret_cast<AlignedMallocFn *>(imp); // the engine's import slot
    } else if (HMODULE crt = GetModuleHandleW(L"ucrtbase.dll")) {
        gAlignedMalloc = reinterpret_cast<AlignedMallocFn>(GetProcAddress(crt, "_aligned_malloc"));
        if (gAlignedMalloc)
            Logf("[pause] __imp__aligned_malloc not found; using ucrtbase.dll _aligned_malloc (the CRT the engine "
                 "imports)");
    }
    if (!gAlignedMalloc)
        missing.emplace_back("__imp__aligned_malloc");
    gButtonCtor = reinterpret_cast<ButtonCtorFn>(
        get({"??0GUIComponentButton@sgg@@QEAA@PEAVMenuScreen@1@@Z", "sgg::GUIComponentButton::GUIComponentButton"}));
    gSetParent = reinterpret_cast<SetParentFn>(get({"?SetParent@GUIComponentButton@sgg@@UEAAXPEAVIGUIComponentContainer@2@@Z",
                                                     "sgg::GUIComponentButton::SetParent"}));
    gPushPtr = reinterpret_cast<PushPtrFn>(
        get({"?push@?$stack@PEAVIUndoRedoRecord@sgg@@V?$vector@PEAVIUndoRedoRecord@sgg@@Vallocator_forge@eastl@@@eastl@@@"
             "eastl@@QEAAX$$QEAPEAVIUndoRedoRecord@sgg@@@Z",
             "eastl::stack<sgg::IUndoRedoRecord *,eastl::vector<sgg::IUndoRedoRecord *,eastl::allocator_forge> >::push"}));
    gFind = reinterpret_cast<FindFn>(get({"?FindComponentWithData@MenuScreen@sgg@@QEAAPEAVGUIComponent@2@AEBV?$basic_"
                                          "string@DVallocator_forge@eastl@@@eastl@@@Z",
                                          "sgg::MenuScreen::FindComponentWithData"}));
    gSetup = reinterpret_cast<SetupFn>(get({"?SetupComponent@ComponentData@sgg@@SAXPEAVGUIComponent@2@AEAV12@@Z",
                                             "sgg::ComponentData::SetupComponent"}));
    gAssign = reinterpret_cast<AssignFn>(get({"?assign@?$basic_string@DVallocator_forge@eastl@@@eastl@@QEAAAEAV12@PEBD0@Z"}));
    gSetDisplayName = reinterpret_cast<SetDisplayNameFn>(
        get({"?SetDisplayName@GUIComponentButton@sgg@@QEAAXPEBD@Z", "sgg::GUIComponentButton::SetDisplayName"}));
    gEmplaceFunction = reinterpret_cast<EmplaceFn>(
        get({"??$emplace_back@AEBV?$function@$$A6AXXZ@eastl@@@?$vector@V?$function@$$A6AXXZ@eastl@@Vallocator_forge@2@@"
             "eastl@@QEAAAEAV?$function@$$A6AXXZ@1@AEBV21@@Z"}));
    gButtonVtbl = static_cast<uintptr_t>(resolve("??_7GUIComponentButton@sgg@@6B@"));
    gTextBoxVtbl = static_cast<uintptr_t>(resolve("??_7GUIComponentTextBox@sgg@@6B@"));

    if (!missing.empty()) {
        std::string list;
        for (const auto &m : missing)
            list += (list.empty() ? "" : ", ") + m;
        Logf("[pause] engine symbol(s) missing: %s; the pause menu Multiplayer settings button is DISABLED",
             list.c_str());
        oPauseCtor = nullptr;
        return false;
    }

    LONG rc = DetourTransactionBegin();
    if (rc == NO_ERROR)
        rc = DetourUpdateThread(GetCurrentThread());
    if (rc == NO_ERROR)
        rc = DetourAttach(reinterpret_cast<PVOID *>(&oPauseCtor), reinterpret_cast<PVOID>(&HPauseScreenCtor));
    if (rc == NO_ERROR)
        rc = DetourTransactionCommit();
    else
        DetourTransactionAbort();
    if (rc != NO_ERROR) {
        Logf("[pause] could not hook sgg::PauseScreen::PauseScreen (error %ld): Multiplayer settings button DISABLED",
             rc);
        oPauseCtor = nullptr;
        return false;
    }
    Logf("[pause] detour on sgg::PauseScreen::PauseScreen: Multiplayer settings button while OnlinePauseMenuEnabled; "
         "PDB layout used: MenuScreen::mComponents +0x%zX, PauseScreen::mExitButton +0x%zX (cross-check), "
         "GUIComponent::mData +0x%zX / mOnActivated +0x%zX; vftable checks %s",
         kScreenComponents, kPauseExitButton, kCompData, kCompOnActivated,
         (gButtonVtbl && gTextBoxVtbl) ? "on" : "off (vftable symbols not found)");
    return true;
}

} // namespace ho::menu
