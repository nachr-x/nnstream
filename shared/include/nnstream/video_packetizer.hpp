#pragma once

#include "nnstream/protocol.hpp"

#include <cstddef>
#include <cstdint>
#include <functional>
#include <unordered_map>
#include <vector>

namespace nn::net {

struct EncodedDatagram {
    std::vector<uint8_t> bytes;
};

struct PacketizedFrame {
    std::vector<EncodedDatagram> datagrams;
    uint32_t pacing_interval_us = 0; // Microseconds between consecutive UDP sends
};

// Computes the optimal per-packet video shard payload size for a given outgoing interface MTU.
// Standard LAN Ethernet (MTU >= 1500) keeps the full 1360-byte payload unchanged;
// VPN/tunnel interfaces (e.g. WireGuard 1420, Tailscale 1280) automatically shrink to avoid IP fragmentation.
uint16_t ComputeVideoShardPayloadForMtu(uint32_t interface_mtu);

// Combines host outgoing interface MTU, optional client outgoing interface MTU, and target bitrate:
// - High-bitrate LAN (>= 60 Mbps, both MTUs >= 1500): keeps full 1360B shard payload unchanged.
// - Low-bitrate WAN/VPN (< 60 Mbps): caps effective MTU at 1280B (1200B shard -> 1264B IPv4+UDP)
//   so router-hosted WireGuard / PPPoE / cellular tunnels NEVER fragment full-size video datagrams.
uint16_t ComputeEffectiveVideoShardPayload(uint32_t host_route_mtu,
                                           uint16_t client_mtu,
                                           uint32_t target_bitrate_kbps);

class VideoPacketizer {
public:
    PacketizedFrame Packetize(uint32_t frame_id,
                              const uint8_t* frame_data,
                              size_t frame_size,
                              uint64_t capture_ts_us,
                              uint16_t frame_flags,
                              proto::CodecType codec,
                              uint16_t fec_percent,
                              uint32_t target_bitrate_kbps,
                              uint16_t target_fps,
                              uint16_t host_encode_10us = 0,
                              uint16_t max_shard_payload = proto::kVideoShardPayloadSize) const;
};

struct ReassembledFrame {
    uint32_t frame_id = 0;
    uint64_t capture_ts_us = 0;
    uint16_t frame_flags = 0;
    uint16_t host_encode_10us = 0;
    proto::CodecType codec = proto::CodecType::Hevc10BitHdr;
    bool recovered_by_fec = false;
    std::vector<uint8_t> data;
};

enum class IdrRequestReason : uint8_t {
    None = 0,
    Prune = 1,       // Incomplete older frame evicted by sliding window or newer frame completion
    FrameGap = 2,    // Whole frame_id gap detected with 0 packets arrived for skipped frame(s)
    AwaitingIdr = 3, // Already gated waiting for IDR; incoming P-frame discarded
};

struct DepacketizerResult {
    bool frame_ready = false;
    bool request_idr = false;
    bool pruned_idr = false;
    IdrRequestReason idr_reason = IdrRequestReason::None;
    uint32_t dropped_frame_id = 0;
    uint32_t expected_data_shards = 0;
    uint32_t lost_data_shards = 0;
    uint32_t fec_recovered_stripes = 0;
    uint32_t dropped_frames = 0;
    ReassembledFrame frame;
};

// Zero-blocking latest-frame-wins video reassembler with per-stripe RS-FEC recovery.
class VideoDepacketizer {
public:
    explicit VideoDepacketizer(uint32_t max_inflight_frames = 3);

    void Reset();

    // Feed a single raw UDP datagram (starting with UdpHeader).
    DepacketizerResult PushDatagram(const uint8_t* data, size_t len);

    uint32_t LastDeliveredFrameId() const { return last_delivered_frame_id_; }
    uint64_t FecRecoveredStripes() const { return fec_recovered_stripes_; }
    uint64_t DroppedFrames() const { return dropped_frames_; }
    bool AwaitingIdr() const { return awaiting_idr_; }

private:
    struct StripeState {
        uint8_t data_shards = 0;
        uint8_t parity_shards = 0;
        uint16_t shard_bytes = 0;
        uint8_t received_count = 0;
        bool completed = false;
        bool used_fec = false;
        std::vector<std::vector<uint8_t>> shards;
        std::vector<bool> present;
    };

    struct FrameState {
        uint32_t frame_id = 0;
        uint32_t frame_byte_size = 0;
        uint64_t capture_ts_us = 0;
        uint16_t frame_flags = 0;
        uint16_t host_encode_10us = 0;
        proto::CodecType codec = proto::CodecType::Hevc10BitHdr;
        uint8_t stripe_count = 0;
        uint8_t completed_stripes = 0;
        bool used_fec = false;
        std::vector<StripeState> stripes;
    };

    void PruneOlderThan(uint32_t min_frame_id,
                        bool& out_dropped,
                        bool& out_pruned_idr,
                        uint32_t& out_dropped_id,
                        uint32_t& out_expected_shards,
                        uint32_t& out_lost_shards,
                        uint32_t& out_dropped_frames);

    uint32_t max_inflight_frames_;
    bool has_delivered_ = false;
    bool awaiting_idr_ = false;
    uint32_t last_delivered_frame_id_ = 0;
    uint32_t highest_seen_frame_id_ = 0;
    uint32_t last_frame_data_shards_ = 0;
    uint64_t fec_recovered_stripes_ = 0;
    uint64_t dropped_frames_ = 0;
    std::unordered_map<uint32_t, FrameState> inflight_;
};

} // namespace nn::net
