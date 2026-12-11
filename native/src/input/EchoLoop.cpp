// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "input/EchoLoop.h"

#include <sstream>

#include "Log.h"

namespace ho::input {

EchoOptions ParseEchoOptions(const std::string &text) {
    EchoOptions o;
    std::istringstream in(text);
    std::string token;
    while (in >> token) {
        const auto eq = token.find('=');
        if (eq == std::string::npos)
            continue;
        const std::string key = token.substr(0, eq);
        const long value = std::strtol(token.c_str() + eq + 1, nullptr, 10);
        if (key == "delay_ms" && value >= 0 && value <= 5000)
            o.delayMs = static_cast<uint32_t>(value);
        else if (key == "loss_pct" && value >= 0 && value <= 100)
            o.lossPercent = static_cast<uint32_t>(value);
        else if (key == "port" && value >= 1 && value <= 65535)
            o.port = static_cast<uint16_t>(value);
    }
    return o;
}

bool EchoLoop::Start(const EchoOptions &options, std::string &error) {
    Stop();
    m_options = options;
    m_host = net::CreateEnetTransport();
    m_client = net::CreateEnetTransport();
    if (!m_host->Host(options.port, 1, "127.0.0.1")) {
        error = "echo host: " + m_host->GetLastError();
        Stop();
        return false;
    }
    if (!m_client->Connect("127.0.0.1", options.port)) {
        error = "echo client: " + m_client->GetLastError();
        Stop();
        return false;
    }
    Logf("[echo] loopback on 127.0.0.1:%u, delay %u ms, artificial loss %u%%", options.port, options.delayMs,
         options.lossPercent);
    return true;
}

void EchoLoop::Stop() {
    if (m_client)
        m_client->Close();
    if (m_host)
        m_host->Close();
    m_client.reset();
    m_host.reset();
    m_delayed.clear();
}

bool EchoLoop::Connected() const {
    return m_client && m_client->GetState() == net::TransportState::Connected;
}

void EchoLoop::Send(std::vector<uint8_t> packet) {
    if (!Connected())
        return;
    if (m_options.lossPercent > 0 && (m_rng() % 100) < m_options.lossPercent) {
        ++m_dropped;
        return;
    }
    if (m_client->Send(net::kAllPeers, net::kChannelUnreliable, false, std::move(packet)))
        ++m_sent;
}

void EchoLoop::Poll(uint64_t nowMs, std::vector<std::vector<uint8_t>> &released) {
    if (m_host) {
        std::vector<net::NetEvent> events;
        m_host->Poll(events);
        for (auto &e : events)
            if (e.type == net::NetEvent::Type::Message)
                m_delayed.emplace_back(nowMs + m_options.delayMs, std::move(e.data));
    }
    if (m_client) { // drain the client's own events (connect notifications)
        std::vector<net::NetEvent> events;
        m_client->Poll(events);
    }
    while (!m_delayed.empty() && m_delayed.front().first <= nowMs) {
        released.push_back(std::move(m_delayed.front().second));
        m_delayed.pop_front();
    }
}

} // namespace ho::input
