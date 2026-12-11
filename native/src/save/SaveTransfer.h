// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Save transfer (DESIGN.md 6.1 decision 9): the host sends the bytes of its save
// to the guest over the reliable channel. Pure logic, shared by HadesOnline.dll
// and net_selftest: SHA-256, the wire messages, chunking, the receiver that
// checks order, sizes and the hash, and the options file merge.
//
// Wire (reliable channel 0, ordinary session messages: msgpack(msgType) ..
// msgpack(map), decoded by OnlinePoll into Lua tables like every other message):
//   "SaveOffer" { p, id, size, sha256 (64 hex), chunks, chunkSize, source,
//                 options = { EasyMode = bool } }
//   "SaveChunk" { p, id, i (0-based), data (msgpack bin) }
// Chunks follow their offer in order on the same reliable, ordered channel.
// Every chunk except the last has exactly chunkSize bytes. The receiver rejects
// anything out of order, of the wrong size, for another transfer, too large, and
// a completed transfer whose length or SHA-256 differs from the offer.
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace ho::save {

constexpr size_t kChunkSize = 32 * 1024;           // 20 chunks for a 600 KB save
constexpr size_t kMaxSaveSize = 16 * 1024 * 1024;  // a Hades save is < 1 MB
constexpr size_t kMaxChunkSize = 60 * 1024;        // < 64 KiB: one msgpack bin16 per chunk

// SHA-256 of a buffer as 64 lowercase hex digits.
std::string Sha256Hex(const uint8_t *data, size_t size);

// Per-PC options that change gameplay and therefore travel with the save
// (docs/M1-results.md "God Mode label": EasyMode lives in ProfileN.sjson, not in
// the save).
struct Options {
    bool hasEasyMode = false;
    bool easyMode = false;
};

struct Offer {
    uint32_t id = 0;
    uint64_t size = 0;
    std::string sha256;
    uint32_t chunks = 0;
    uint32_t chunkSize = 0;
    std::string source; // file name on the host, e.g. "Profile2.sav" (informative)
    Options options;
};

Offer MakeOffer(uint32_t id, const std::vector<uint8_t> &bytes, const std::string &source, const Options &options,
                size_t chunkSize = kChunkSize);
// "" if the offer is acceptable, otherwise the reason.
std::string ValidateOffer(const Offer &offer);

// Complete messages (msgType + payload) as OnlineSend would produce them.
std::vector<uint8_t> EncodeOfferMessage(const Offer &offer, int playerId, const char *msgType = "SaveOffer");
std::vector<uint8_t> EncodeChunkMessage(uint32_t id, uint32_t index, const uint8_t *data, size_t size, int playerId,
                                        const char *msgType = "SaveChunk");
// The session message "Bye" {p, reason} (scripts/net/Session.lua), for native
// code that ends the session itself (decision 11 item 5: the guest loads its own save).
std::vector<uint8_t> EncodeByeMessage(int playerId, const std::string &reason);
// Offer + every chunk of `bytes`, in sending order.
// M2: the same wire carries the host's CurrentRun as "RunOffer" / "RunChunk" (save/RunTransfer.h).
std::vector<std::vector<uint8_t>> EncodeTransfer(const Offer &offer, const std::vector<uint8_t> &bytes, int playerId,
                                                 const char *offerType = "SaveOffer", const char *chunkType = "SaveChunk");

class Receiver {
  public:
    enum class State { Idle, Receiving, Complete, Failed };

    // Starts a new transfer (drops any earlier one). Returns "" or the reason the
    // offer was refused (then State::Failed).
    std::string Begin(const Offer &offer);
    // Adds the next chunk. Returns "" or the reason (then State::Failed). After the
    // last chunk the length and the SHA-256 are checked: State::Complete or Failed.
    std::string AddChunk(uint32_t id, uint32_t index, const uint8_t *data, size_t size);
    void Reset();

    State GetState() const { return m_state; }
    const Offer &CurrentOffer() const { return m_offer; }
    const std::vector<uint8_t> &Bytes() const { return m_bytes; }
    uint32_t ChunksReceived() const { return m_next; }
    int Percent() const;
    const std::string &Error() const { return m_error; }

  private:
    std::string Fail(const std::string &why);
    State m_state = State::Idle;
    Offer m_offer;
    std::vector<uint8_t> m_bytes;
    uint32_t m_next = 0;
    std::string m_error;
};

const char *ToString(Receiver::State state);

// The guest's options file for the copy: the guest's own ProfileN.sjson text
// (window size, controls, audio stay as on this PC) with the host's gameplay
// options put in. Simple line-based SJSON edit: an existing "EasyMode = ..."
// line is replaced, otherwise one is added after the opening brace; an empty or
// unusable text gives a minimal file.
std::string MergeOptions(const std::string &guestSjson, const Options &options);

// The gameplay options written in a ProfileN.sjson text (EasyMode absent = false,
// as the engine treats it).
Options OptionsFromSjson(const std::string &sjson);

} // namespace ho::save
