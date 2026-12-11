// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Engine-Lua shim (DESIGN.md 6.1, decision 1).
//
// The game links Lua 5.2 statically into EngineWin64s*.dll; lua52.dll in the
// exe folder is a *second* copy with its own statics (dummynode, longjmp target).
// Our code therefore never calls a Lua function directly. Every Lua C API call
// made by HadesOnline goes through the function-pointer table `ho::lua::g_api`:
//   * in the game, the table is filled from the engine PDB by symbol name
//     (IModApi::GetSymbolAddress), so we call the engine's own Lua;
//   * in net_selftest.exe the same table is bound to a real Lua 5.2 library.
//
// Usage: include this header INSTEAD of <lua.hpp> in every file of ho_core.
// It pulls in the Lua 5.2 headers for types and constants only and then
// redefines each API name we use as a macro that calls through g_api, so code
// keeps the familiar spelling (lua_pushstring(L, "x")). Using an API function
// that is not in the table is a link error for HadesOnline.dll (it does not link
// any Lua library), which is exactly what we want.
#pragma once

#include <lua.hpp>

#include <cstdint>
#include <string>
#include <vector>

namespace ho::lua {

struct Api {
    // stack
    int (*gettop)(lua_State *L);
    void (*settop)(lua_State *L, int idx);
    int (*absindex)(lua_State *L, int idx);
    int (*checkstack)(lua_State *L, int n);
    void (*pushvalue)(lua_State *L, int idx);
    void (*remove)(lua_State *L, int idx);
    void (*insert)(lua_State *L, int idx);
    // access
    int (*type)(lua_State *L, int idx);
    const char *(*typename_)(lua_State *L, int tp);
    lua_Number (*tonumberx)(lua_State *L, int idx, int *isnum);
    int (*toboolean)(lua_State *L, int idx);
    const char *(*tolstring)(lua_State *L, int idx, size_t *len);
    size_t (*rawlen)(lua_State *L, int idx);
    void *(*touserdata)(lua_State *L, int idx);
    // push
    void (*pushnil)(lua_State *L);
    void (*pushnumber)(lua_State *L, lua_Number n);
    const char *(*pushlstring)(lua_State *L, const char *s, size_t l);
    const char *(*pushstring)(lua_State *L, const char *s);
    void (*pushboolean)(lua_State *L, int b);
    void (*pushcclosure)(lua_State *L, lua_CFunction fn, int n);
    void (*pushlightuserdata)(lua_State *L, void *p);
    // tables / globals
    void (*createtable)(lua_State *L, int narr, int nrec);
    void (*getfield)(lua_State *L, int idx, const char *k);
    void (*setfield)(lua_State *L, int idx, const char *k);
    void (*rawget)(lua_State *L, int idx);
    void (*rawset)(lua_State *L, int idx);
    void (*rawgeti)(lua_State *L, int idx, int n);
    void (*rawseti)(lua_State *L, int idx, int n);
    int (*next)(lua_State *L, int idx);
    void (*getglobal)(lua_State *L, const char *name);
    void (*setglobal)(lua_State *L, const char *name);
    // calls / loading
    int (*pcallk)(lua_State *L, int nargs, int nresults, int errfunc, int ctx, lua_CFunction k);
    int (*loadbufferx)(lua_State *L, const char *buff, size_t sz, const char *name, const char *mode);
};

// The one table every HadesOnline source uses. Zero until bound.
extern Api g_api;

// One entry per table slot: the C symbol name and the slot address.
struct ApiSlot {
    const char *symbol;
    void **slot;
};
std::vector<ApiSlot> ApiSlots();

using SymbolResolver = uint64_t (*)(const char *name);

// Fills g_api from a resolver (IModApi::GetSymbolAddress in the game).
// All-or-nothing: if any symbol is missing, g_api is left unbound, the
// missing names are returned in `missing` and the function returns false.
bool BindApi(SymbolResolver resolve, std::vector<std::string> &missing);

// Binds from an already filled table (net_selftest: a real Lua library).
void BindApi(const Api &api);

bool IsApiBound();

} // namespace ho::lua

// ---------------------------------------------------------------------------
// Redirect the Lua C API names used in HadesOnline to the table. The Lua
// convenience macros (lua_pop, lua_tostring, lua_register, lua_pcall, ...)
// expand to these names and are redirected as well.
// ---------------------------------------------------------------------------
#define lua_gettop(L) (::ho::lua::g_api.gettop(L))
#define lua_settop(L, i) (::ho::lua::g_api.settop((L), (i)))
#define lua_absindex(L, i) (::ho::lua::g_api.absindex((L), (i)))
#define lua_checkstack(L, n) (::ho::lua::g_api.checkstack((L), (n)))
#define lua_pushvalue(L, i) (::ho::lua::g_api.pushvalue((L), (i)))
#define lua_remove(L, i) (::ho::lua::g_api.remove((L), (i)))
#define lua_insert(L, i) (::ho::lua::g_api.insert((L), (i)))
#define lua_type(L, i) (::ho::lua::g_api.type((L), (i)))
#define lua_typename(L, t) (::ho::lua::g_api.typename_((L), (t)))
#define lua_tonumberx(L, i, n) (::ho::lua::g_api.tonumberx((L), (i), (n)))
#define lua_toboolean(L, i) (::ho::lua::g_api.toboolean((L), (i)))
#define lua_tolstring(L, i, n) (::ho::lua::g_api.tolstring((L), (i), (n)))
#define lua_rawlen(L, i) (::ho::lua::g_api.rawlen((L), (i)))
#define lua_touserdata(L, i) (::ho::lua::g_api.touserdata((L), (i)))
#define lua_pushnil(L) (::ho::lua::g_api.pushnil(L))
#define lua_pushnumber(L, n) (::ho::lua::g_api.pushnumber((L), (n)))
#define lua_pushlstring(L, s, l) (::ho::lua::g_api.pushlstring((L), (s), (l)))
#define lua_pushstring(L, s) (::ho::lua::g_api.pushstring((L), (s)))
#define lua_pushboolean(L, b) (::ho::lua::g_api.pushboolean((L), (b)))
#define lua_pushcclosure(L, f, n) (::ho::lua::g_api.pushcclosure((L), (f), (n)))
#define lua_pushlightuserdata(L, p) (::ho::lua::g_api.pushlightuserdata((L), (p)))
#define lua_createtable(L, a, r) (::ho::lua::g_api.createtable((L), (a), (r)))
#define lua_getfield(L, i, k) (::ho::lua::g_api.getfield((L), (i), (k)))
#define lua_setfield(L, i, k) (::ho::lua::g_api.setfield((L), (i), (k)))
#define lua_rawget(L, i) (::ho::lua::g_api.rawget((L), (i)))
#define lua_rawset(L, i) (::ho::lua::g_api.rawset((L), (i)))
#define lua_rawgeti(L, i, n) (::ho::lua::g_api.rawgeti((L), (i), (n)))
#define lua_rawseti(L, i, n) (::ho::lua::g_api.rawseti((L), (i), (n)))
#define lua_next(L, i) (::ho::lua::g_api.next((L), (i)))
#define lua_getglobal(L, n) (::ho::lua::g_api.getglobal((L), (n)))
#define lua_setglobal(L, n) (::ho::lua::g_api.setglobal((L), (n)))
#define lua_pcallk(L, a, r, e, c, k) (::ho::lua::g_api.pcallk((L), (a), (r), (e), (c), (k)))
#define luaL_loadbufferx(L, b, s, n, m) (::ho::lua::g_api.loadbufferx((L), (b), (s), (n), (m)))
