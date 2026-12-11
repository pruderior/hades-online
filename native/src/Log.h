// Hades Online - MIT License, Copyright (c) Hades Online contributors
#pragma once

#include <filesystem>
#include <string>

namespace ho {

// Thread-safe line logger. Every line gets a local timestamp and is flushed
// immediately so the log survives a game crash.
class Log {
  public:
    // Opens (append) the given file. Safe to call more than once; later calls
    // switch the file. Returns false if the file cannot be opened.
    static bool Open(const std::filesystem::path &file);

    // Default location: <Documents>\Saved Games\Hades\HadesOnline.log, where
    // <Documents> is the user's Documents known folder (it may be redirected,
    // e.g. to OneDrive), i.e. the folder the game itself keeps its saves in.
    static std::filesystem::path DefaultPath();

    static void Write(const std::string &text);
    static std::filesystem::path CurrentPath();

    // Also echo every line to stdout (used by the test executable).
    static void SetEcho(bool echo);
};

void Logf(const char *fmt, ...);

// UTF-8 form of a path (never throws, unlike path::string()).
std::string ToUtf8(const std::filesystem::path &p);

} // namespace ho
