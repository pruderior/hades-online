// Hades Online - MIT License, Copyright (c) Hades Online contributors
#pragma once

#include <string>

namespace ho::lua {
struct Api;
}

namespace ho::test {

void Check(bool cond, const std::string &what);
int Failures();
int Checks();

ho::lua::Api RealLuaApi(); // tests/LuaApiReal.cpp

void TestInput();                                   // tests/InputTest.cpp
void TestSession(const std::string &sessionLuaPath); // tests/SessionTest.cpp
void TestSave();                                    // tests/SaveTest.cpp
void TestSteam(const std::string &sessionLuaPath);   // tests/SteamTest.cpp (0.5.0)
void TestRoom();                                    // tests/RoomTest.cpp (0.6.0, M2 stage 1)
void TestEnemy();                                   // tests/EnemyTest.cpp (0.6.0, M2 stage 2)

} // namespace ho::test
