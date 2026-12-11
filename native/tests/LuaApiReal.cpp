// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// net_selftest only: binds the engine-Lua shim table to a real Lua 5.2 library
// (the lua52.dll built from the vendored sources). Taking the address of a name
// such as lua_gettop does not invoke the shim's function-like macro, so these
// are the real library functions.
#include "lua/LuaApi.h"

namespace ho::test {

ho::lua::Api RealLuaApi() {
    ho::lua::Api a{};
    a.gettop = &::lua_gettop;
    a.settop = &::lua_settop;
    a.absindex = &::lua_absindex;
    a.checkstack = &::lua_checkstack;
    a.pushvalue = &::lua_pushvalue;
    a.remove = &::lua_remove;
    a.insert = &::lua_insert;
    a.type = &::lua_type;
    a.typename_ = &::lua_typename;
    a.tonumberx = &::lua_tonumberx;
    a.toboolean = &::lua_toboolean;
    a.tolstring = &::lua_tolstring;
    a.rawlen = &::lua_rawlen;
    a.touserdata = &::lua_touserdata;
    a.pushnil = &::lua_pushnil;
    a.pushnumber = &::lua_pushnumber;
    a.pushlstring = &::lua_pushlstring;
    a.pushstring = &::lua_pushstring;
    a.pushboolean = &::lua_pushboolean;
    a.pushcclosure = &::lua_pushcclosure;
    a.pushlightuserdata = &::lua_pushlightuserdata;
    a.createtable = &::lua_createtable;
    a.getfield = &::lua_getfield;
    a.setfield = &::lua_setfield;
    a.rawget = &::lua_rawget;
    a.rawset = &::lua_rawset;
    a.rawgeti = &::lua_rawgeti;
    a.rawseti = &::lua_rawseti;
    a.next = &::lua_next;
    a.getglobal = &::lua_getglobal;
    a.setglobal = &::lua_setglobal;
    a.pcallk = &::lua_pcallk;
    a.loadbufferx = &::luaL_loadbufferx;
    return a;
}

} // namespace ho::test
