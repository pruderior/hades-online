cmake_minimum_required(VERSION 3.20)

project(HadesOnline VERSION 0.6.17 LANGUAGES C CXX)
# The version string the mod reports (handshake, logs, lobby data).
set(HO_VERSION_STRING "0.6.17")

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(NOT MSVC)
    message(FATAL_ERROR "HadesOnline is built with MSVC only (the game is Windows x64)")
endif()

# Static CRT, same as the upstream mods.
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")

# Put every executable / DLL of one configuration into one folder so the test
# executable finds lua52.dll next to it.
set(CMAKE_RUNTIME_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}/bin)
set(CMAKE_LIBRARY_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}/bin)

set(HO_UPSTREAM ${CMAKE_CURRENT_SOURCE_DIR}/../upstream)
set(HO_LUA_DIR ${HO_UPSTREAM}/HadesModLoader/libs/lua-5.2.2/src)
set(HO_MODAPI_DIR ${HO_UPSTREAM}/HadesModLoader/core/src/include)
set(HO_DETOURS_DIR ${HO_UPSTREAM}/HadesModLoader/libs/libdetours/Detours/src)

if(NOT EXISTS ${HO_LUA_DIR}/lua.h)
    message(FATAL_ERROR "Lua 5.2.2 sources not found at ${HO_LUA_DIR}; run: git submodule update --init --recursive")
endif()
if(NOT EXISTS ${HO_DETOURS_DIR}/detours.h)
    message(FATAL_ERROR "Detours not found at ${HO_DETOURS_DIR}; run: git submodule update --init --recursive")
endif()

# ---------------------------------------------------------------------------
# Lua 5.2.2 -> lua52.dll + import library, for net_selftest.exe ONLY.
# HadesOnline.dll does not link any Lua library: in the game every Lua call goes
# through the engine-Lua shim (src/lua/LuaApi.h), bound to the engine's own
# statically linked Lua by PDB symbol (DESIGN.md 6.1, decision 1).
# ---------------------------------------------------------------------------
file(GLOB HO_LUA_SOURCES ${HO_LUA_DIR}/*.c)
list(REMOVE_ITEM HO_LUA_SOURCES ${HO_LUA_DIR}/lua.c ${HO_LUA_DIR}/luac.c)
add_library(ho_lua52 SHARED ${HO_LUA_SOURCES})
set_target_properties(ho_lua52 PROPERTIES OUTPUT_NAME "lua52")
target_compile_definitions(ho_lua52 PRIVATE LUA_BUILD_AS_DLL _CRT_SECURE_NO_WARNINGS)
target_include_directories(ho_lua52 PUBLIC ${HO_LUA_DIR})

# ---------------------------------------------------------------------------
# ENet (MIT), compiled from the git submodule as a static library.
# ---------------------------------------------------------------------------
set(HO_ENET_DIR ${CMAKE_CURRENT_SOURCE_DIR}/third_party/enet)
if(NOT EXISTS ${HO_ENET_DIR}/include/enet/enet.h)
    message(FATAL_ERROR "ENet not found at ${HO_ENET_DIR}; run: git submodule update --init")
endif()
add_library(ho_enet STATIC
    ${HO_ENET_DIR}/callbacks.c
    ${HO_ENET_DIR}/compress.c
    ${HO_ENET_DIR}/host.c
    ${HO_ENET_DIR}/list.c
    ${HO_ENET_DIR}/packet.c
    ${HO_ENET_DIR}/peer.c
    ${HO_ENET_DIR}/protocol.c
    ${HO_ENET_DIR}/win32.c)
target_include_directories(ho_enet PUBLIC ${HO_ENET_DIR}/include)
target_compile_definitions(ho_enet PRIVATE _WINSOCK_DEPRECATED_NO_WARNINGS _CRT_SECURE_NO_WARNINGS)
target_compile_options(ho_enet PRIVATE /wd5287) # enum mixing in upstream ENet code, harmless
target_link_libraries(ho_enet PUBLIC ws2_32 winmm)

# ---------------------------------------------------------------------------
# Microsoft Detours (MIT), vendored by upstream HadesModLoader.
# ---------------------------------------------------------------------------
add_library(ho_detours STATIC
    ${HO_DETOURS_DIR}/detours.cpp
    ${HO_DETOURS_DIR}/disasm.cpp
    ${HO_DETOURS_DIR}/modules.cpp)
target_include_directories(ho_detours PUBLIC ${HO_DETOURS_DIR})
target_compile_definitions(ho_detours PRIVATE WIN32_LEAN_AND_MEAN _CRT_SECURE_NO_WARNINGS)
target_compile_options(ho_detours PRIVATE /W0)

# ---------------------------------------------------------------------------
# Core code shared by the mod DLL and the test executable. Lua headers only:
# the Lua functions come from the shim table at runtime.
# ---------------------------------------------------------------------------
add_library(ho_core STATIC
    src/Log.cpp
    src/app/Instance.cpp
    src/app/Focus.cpp
    src/net/EnetTransport.cpp
    src/net/Slots.cpp
    src/net/MsgPeek.cpp
    src/net/SteamApi.cpp
    src/net/SteamLogic.cpp
    src/net/SteamTransport.cpp
    src/net/SteamLobby.cpp
    src/net/CompositeTransport.cpp
    src/lua/LuaApi.cpp
    src/lua/LuaCodec.cpp
    src/lua/LuaBindings.cpp
    src/input/VirtualPad.cpp
    src/input/JitterBuffer.cpp
    src/input/DemoDriver.cpp
    src/input/EchoLoop.cpp
    src/input/InputModule.cpp
    src/input/FakePeer.cpp
    src/dev/SaveGuardRules.cpp
    src/save/SaveTransfer.cpp
    src/save/SaveShare.cpp
    src/save/RunTransfer.cpp
    src/save/SaveBindings.cpp)
target_include_directories(ho_core PUBLIC src ${HO_MODAPI_DIR} ${HO_LUA_DIR})
target_compile_definitions(ho_core PUBLIC WIN32_LEAN_AND_MEAN NOMINMAX _WIN32_WINNT=0x0A00
    HO_VERSION="${HO_VERSION_STRING}")
target_link_libraries(ho_core PUBLIC ho_enet shell32 ole32)

# ---------------------------------------------------------------------------
# CoopMod native code ported from upstream HadesCoopMod (MIT, TheNormalnij),
# see src/coop and NOTICE. Kept close to upstream, hence its own warning level.
# ---------------------------------------------------------------------------
add_library(ho_coop STATIC
    src/coop/CoopContext.cpp
    src/coop/HookTable.cpp
    src/coop/extensions/LuaFunctionDefs.cpp
    src/coop/extensions/PlayerManagerExtension.cpp)
target_include_directories(ho_coop PUBLIC src/coop)
target_precompile_headers(ho_coop PRIVATE src/coop/pch.h)
target_link_libraries(ho_coop PUBLIC ho_core)
target_compile_options(ho_coop PRIVATE /W3 /permissive- /utf-8 /wd4267 /wd4018 /wd4244)

# The mod DLL loaded by HadesModCore (meta.sjson: Library = "HadesOnline.dll").
add_library(HadesOnline SHARED src/main.cpp src/input/EngineInput.cpp src/dev/SlotGuard.cpp src/save/EngineSave.cpp
    src/app/EngineFocus.cpp src/app/ExitHook.cpp src/app/InstanceBypass.cpp
    src/app/GiveUpGate.cpp src/app/BugReportGate.cpp src/menu/PauseMenuButton.cpp)
target_link_libraries(HadesOnline PRIVATE ho_core ho_coop ho_detours)

# Native self-test (no game needed); binds the shim to a real Lua 5.2.
add_executable(net_selftest tests/net_selftest.cpp tests/LuaApiReal.cpp tests/InputTest.cpp tests/SessionTest.cpp tests/SaveTest.cpp tests/SteamTest.cpp
    tests/RoomTest.cpp tests/EnemyTest.cpp)
target_link_libraries(net_selftest PRIVATE ho_core ho_lua52)
target_compile_definitions(net_selftest PRIVATE
    HO_SELFTEST_LUA="${CMAKE_CURRENT_SOURCE_DIR}/../mod/HadesOnline/SelfTest.lua"
    HO_MOD_DIR="${CMAKE_CURRENT_SOURCE_DIR}/../mod/HadesOnline")

foreach(t ho_core HadesOnline net_selftest)
    target_compile_options(${t} PRIVATE /W4 /permissive- /utf-8)
endforeach()
