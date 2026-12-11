// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Echo mode transport (DESIGN.md 6.1 decision 5): local input packets travel
// through a real ENet connection on 127.0.0.1 inside this process, get an
// artificial delay (and optional artificial loss), and come back as if they
// were the remote player's. The puppet then copies the local hero with a delay,
// which exercises capture + wire format + transport + jitter buffer + injection
// on one PC.
#pragma once

#include <cstdint>
#include <deque>
#include <memory>
#include <random>
#include <string>
#include <vector>

#include "net/ITransport.h"

namespace ho::input {

struct EchoOptions {
    uint16_t port = 27019;
    uint32_t delayMs = 120;
    uint32_t lossPercent = 0; // dropped before sending, 0..100
};

// Parses "delay_ms=150 loss_pct=5 port=27019" (any whitespace/newlines; unknown
// keys ignored). Used for the content of echo.flag.
EchoOptions ParseEchoOptions(const std::string &text);

class EchoLoop {
  public:
    ~EchoLoop() { Stop(); }
    bool Start(const EchoOptions &options, std::string &error);
    void Stop();
    bool Running() const { return m_host != nullptr; }
    bool Connected() const;
    void Send(std::vector<uint8_t> packet);
    // Moves every packet whose artificial delay has elapsed into `released`.
    void Poll(uint64_t nowMs, std::vector<std::vector<uint8_t>> &released);
    uint64_t Sent() const { return m_sent; }
    uint64_t DroppedArtificially() const { return m_dropped; }
    const EchoOptions &Options() const { return m_options; }

  private:
    EchoOptions m_options;
    std::unique_ptr<net::ITransport> m_host;
    std::unique_ptr<net::ITransport> m_client;
    std::deque<std::pair<uint64_t, std::vector<uint8_t>>> m_delayed;
    std::mt19937 m_rng{4242};
    uint64_t m_sent = 0;
    uint64_t m_dropped = 0;
};

} // namespace ho::input
