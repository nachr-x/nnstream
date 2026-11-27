#include "nnstream/video_packetizer.hpp"

#include "nnstream/fec.hpp"

#include <algorithm>
#include <cstring>

namespace nn::net {

namespace {

constexpr size_t kMinVideoDatagramSize = sizeof(proto::UdpHeader) + sizeof(proto::VideoPacketHeader);

uint8_t ComputeParityCount(size_t data_shards, uint16_t fec_percent) {
    if (fec_percent == 0 || data_shards == 0) {
        return 0;
    }
    const uint16_t clamped = std::min<uint16_t>(fec_percent, 25);
    size_t parity = (data_shards * clamped + 99) / 100;
    parity = std::max<size_t>(1, parity);
    parity = std::min<size_t>(parity, fec::kMaxParityShards);
    return static_cast<uint8_t>(parity);
}

} // namespace

uint16_t ComputeVideoShardPayloadForMtu(uint32_t interface_mtu) {
    if (interface_mtu == 0 || interface_mtu >= 1500) {
        return proto::kVideoShardPayloadSize;
    }
    // Reserve 80 bytes: IPv4(20) + UDP(8) + UdpHeader(8) + VideoPacketHeader(28) + 16B safety headroom.
    constexpr uint32_t kTunnelFramingReserve = 80;
    const uint32_t candidate = (interface_mtu > kTunnelFramingReserve) ? (interface_mtu - kTunnelFramingReserve) : 512u;
    return static_cast<uint16_t>(std::clamp<uint32_t>(candidate, 512u, proto::kVideoShardPayloadSize));
}

PacketizedFrame VideoPacketizer::Packetize(uint32_t frame_id,
                                           const uint8_t* frame_data,
                                           size_t frame_size,
                                           uint64_t capture_ts_us,
                                           uint16_t frame_flags,
                                           proto::CodecType codec,
                                           uint16_t fec_percent,
                                           uint32_t target_bitrate_kbps,
                                           uint16_t target_fps,
                                           uint16_t host_encode_10us,
                                           uint16_t max_shard_payload) const {
    PacketizedFrame out;
    if (!frame_data || frame_size == 0) {
        return out;
    }

    const size_t shard_payload =
        (max_shard_payload == 0)
            ? static_cast<size_t>(proto::kVideoShardPayloadSize)
            : static_cast<size_t>(std::clamp<uint16_t>(max_shard_payload, 256u, proto::kVideoShardPayloadSize));
    const size_t total_data_shards = (frame_size + shard_payload - 1) / shard_payload;
    const size_t stripe_count = (total_data_shards + fec::kMaxDataShards - 1) / fec::kMaxDataShards;
    if (stripe_count == 0 || stripe_count > 255) {
        return out;
    }

    std::vector<uint8_t> padded_tail;
    std::vector<const uint8_t*> stripe_ptrs;
    std::vector<std::vector<uint8_t>> parity_bufs;

    size_t offset = 0;
    for (size_t s = 0; s < stripe_count; ++s) {
        const size_t remaining_shards = total_data_shards - s * fec::kMaxDataShards;
        const size_t k = std::min<size_t>(remaining_shards, fec::kMaxDataShards);
        const size_t stripe_remaining_bytes = frame_size - offset;
        const uint16_t stripe_shard_bytes = static_cast<uint16_t>(
            std::min<size_t>(shard_payload, (stripe_remaining_bytes + k - 1) / k));

        stripe_ptrs.clear();
        stripe_ptrs.reserve(k);

        // Prepare k equal-sized data shards (pad final shard with zeros if needed).
        std::vector<std::vector<uint8_t>> owned_shards;
        owned_shards.reserve(k);
        for (size_t d = 0; d < k; ++d) {
            const size_t avail = offset < frame_size ? std::min<size_t>(stripe_shard_bytes, frame_size - offset) : 0;
            if (avail == stripe_shard_bytes) {
                stripe_ptrs.push_back(frame_data + offset);
            } else {
                owned_shards.emplace_back(stripe_shard_bytes, static_cast<uint8_t>(0));
                if (avail > 0) {
                    std::memcpy(owned_shards.back().data(), frame_data + offset, avail);
                }
                stripe_ptrs.push_back(owned_shards.back().data());
            }
            offset += avail;
        }

        const uint8_t parity_count = ComputeParityCount(k, fec_percent);
        parity_bufs.clear();
        if (parity_count > 0) {
            fec::ReedSolomon::Encode(stripe_ptrs, stripe_shard_bytes, parity_count, parity_bufs);
        }

        const auto emit_shard = [&](uint8_t shard_idx, const uint8_t* ptr) {
            EncodedDatagram dg;
            dg.bytes.resize(kMinVideoDatagramSize + stripe_shard_bytes);

            proto::UdpHeader uh{};
            uh.magic = proto::kMagic;
            uh.packet_type = static_cast<uint8_t>(proto::UdpPacketType::VideoShard);
            uh.flags = 0;
            uh.payload_len = static_cast<uint16_t>(sizeof(proto::VideoPacketHeader) + stripe_shard_bytes);

            proto::VideoPacketHeader vh{};
            vh.frame_id = frame_id;
            vh.frame_byte_size = static_cast<uint32_t>(frame_size);
            vh.capture_ts_us = capture_ts_us;
            vh.frame_flags = frame_flags;
            vh.shard_bytes = stripe_shard_bytes;
            vh.stripe_idx = static_cast<uint8_t>(s);
            vh.stripe_count = static_cast<uint8_t>(stripe_count);
            vh.shard_idx = shard_idx;
            vh.data_shards = static_cast<uint8_t>(k);
            vh.parity_shards = parity_count;
            vh.codec = static_cast<uint8_t>(codec);
            vh.host_encode_10us = host_encode_10us;

            std::memcpy(dg.bytes.data(), &uh, sizeof(uh));
            std::memcpy(dg.bytes.data() + sizeof(uh), &vh, sizeof(vh));
            std::memcpy(dg.bytes.data() + kMinVideoDatagramSize, ptr, stripe_shard_bytes);
            out.datagrams.push_back(std::move(dg));
        };

        for (size_t d = 0; d < k; ++d) {
            emit_shard(static_cast<uint8_t>(d), stripe_ptrs[d]);
        }
        for (size_t p = 0; p < parity_count; ++p) {
            emit_shard(static_cast<uint8_t>(k + p), parity_bufs[p].data());
        }
    }

    // Ultra-low-latency line-rate pacing:
    // Small frames (<= 24 packets, ~33KB) blast immediately with 0 pacing delay.
    // Larger 4K/5K frames pace at ~650 Mbps (~17us/packet), capped at 25% of frame budget
    // so they never saturate switch micro-buffers and never delay the next frame.
    if (out.datagrams.size() > 24 && target_fps > 0) {
        const uint32_t frame_budget_us = 1000000u / target_fps;
        const uint32_t max_window_us = (frame_budget_us * 25u) / 100u;
        const uint32_t by_window = max_window_us / static_cast<uint32_t>(out.datagrams.size());
        const uint32_t target_line_us = (target_bitrate_kbps >= 150000) ? 14u : 18u;
        out.pacing_interval_us = std::min(by_window, target_line_us);
    } else {
        out.pacing_interval_us = 0;
    }

    return out;
}

VideoDepacketizer::VideoDepacketizer(uint32_t max_inflight_frames)
    : max_inflight_frames_(std::max<uint32_t>(1, max_inflight_frames)) {}

void VideoDepacketizer::Reset() {
    has_delivered_ = false;
    last_delivered_frame_id_ = 0;
    highest_seen_frame_id_ = 0;
    fec_recovered_stripes_ = 0;
    dropped_frames_ = 0;
    inflight_.clear();
}

void VideoDepacketizer::PruneOlderThan(uint32_t min_frame_id, bool& out_dropped, uint32_t& out_dropped_id) {
    for (auto it = inflight_.begin(); it != inflight_.end();) {
        if (it->first < min_frame_id) {
            out_dropped = true;
            out_dropped_id = std::max(out_dropped_id, it->first);
            ++dropped_frames_;
            it = inflight_.erase(it);
        } else {
            ++it;
        }
    }
}

DepacketizerResult VideoDepacketizer::PushDatagram(const uint8_t* data, size_t len) {
    DepacketizerResult res;
    if (!data || len < kMinVideoDatagramSize) {
        return res;
    }

    proto::UdpHeader uh{};
    proto::VideoPacketHeader vh{};
    std::memcpy(&uh, data, sizeof(uh));
    std::memcpy(&vh, data + sizeof(uh), sizeof(vh));

    if (uh.magic != proto::kMagic ||
        uh.packet_type != static_cast<uint8_t>(proto::UdpPacketType::VideoShard)) {
        return res;
    }

    const size_t payload_len = len - kMinVideoDatagramSize;
    if (vh.stripe_count == 0 || vh.stripe_idx >= vh.stripe_count ||
        vh.data_shards == 0 || vh.data_shards > fec::kMaxDataShards ||
        vh.parity_shards > fec::kMaxParityShards ||
        vh.shard_idx >= static_cast<uint32_t>(vh.data_shards) + vh.parity_shards ||
        vh.shard_bytes == 0 || payload_len != vh.shard_bytes) {
        return res;
    }

    // Discard late packets belonging to already-delivered or superseded frames.
    if (has_delivered_ && vh.frame_id <= last_delivered_frame_id_) {
        return res;
    }

    if (vh.frame_id > highest_seen_frame_id_) {
        highest_seen_frame_id_ = vh.frame_id;
        if (highest_seen_frame_id_ > max_inflight_frames_) {
            const uint32_t min_keep = highest_seen_frame_id_ - max_inflight_frames_ + 1;
            bool dropped = false;
            uint32_t dropped_id = 0;
            PruneOlderThan(min_keep, dropped, dropped_id);
            if (dropped) {
                res.request_idr = true;
                res.dropped_frame_id = dropped_id;
            }
        }
    }

    auto& frame = inflight_[vh.frame_id];
    if (frame.stripe_count == 0) {
        frame.frame_id = vh.frame_id;
        frame.frame_byte_size = vh.frame_byte_size;
        frame.capture_ts_us = vh.capture_ts_us;
        frame.frame_flags = vh.frame_flags;
        frame.host_encode_10us = vh.host_encode_10us;
        frame.codec = static_cast<proto::CodecType>(vh.codec);
        frame.stripe_count = vh.stripe_count;
        frame.stripes.resize(vh.stripe_count);
    } else if (frame.stripe_count != vh.stripe_count || frame.frame_byte_size != vh.frame_byte_size) {
        return res;
    }

    auto& stripe = frame.stripes[vh.stripe_idx];
    if (stripe.completed) {
        return res;
    }

    if (stripe.data_shards == 0) {
        stripe.data_shards = vh.data_shards;
        stripe.parity_shards = vh.parity_shards;
        stripe.shard_bytes = vh.shard_bytes;
        const size_t total = static_cast<size_t>(vh.data_shards) + vh.parity_shards;
        stripe.shards.resize(total);
        stripe.present.assign(total, false);
    } else if (stripe.data_shards != vh.data_shards ||
               stripe.parity_shards != vh.parity_shards ||
               stripe.shard_bytes != vh.shard_bytes) {
        return res;
    }

    if (!stripe.present[vh.shard_idx]) {
        stripe.shards[vh.shard_idx].assign(data + kMinVideoDatagramSize,
                                           data + kMinVideoDatagramSize + vh.shard_bytes);
        stripe.present[vh.shard_idx] = true;
        ++stripe.received_count;
    }

    if (stripe.received_count >= stripe.data_shards) {
        bool missing_data = false;
        for (size_t i = 0; i < stripe.data_shards; ++i) {
            if (!stripe.present[i]) {
                missing_data = true;
                break;
            }
        }
        if (missing_data) {
            if (!fec::ReedSolomon::Decode(stripe.data_shards,
                                          stripe.parity_shards,
                                          stripe.shard_bytes,
                                          stripe.shards,
                                          stripe.present)) {
                return res;
            }
            stripe.used_fec = true;
            frame.used_fec = true;
            ++fec_recovered_stripes_;
        }
        stripe.completed = true;
        ++frame.completed_stripes;
    }

    if (frame.completed_stripes == frame.stripe_count) {
        res.frame_ready = true;
        res.frame.frame_id = frame.frame_id;
        res.frame.capture_ts_us = frame.capture_ts_us;
        res.frame.frame_flags = frame.frame_flags;
        res.frame.host_encode_10us = frame.host_encode_10us;
        res.frame.codec = frame.codec;
        res.frame.recovered_by_fec = frame.used_fec;
        res.frame.data.reserve(frame.frame_byte_size);

        size_t remaining = frame.frame_byte_size;
        for (const auto& s : frame.stripes) {
            for (size_t d = 0; d < s.data_shards && remaining > 0; ++d) {
                const size_t copy_len = std::min<size_t>(remaining, s.shard_bytes);
                res.frame.data.insert(res.frame.data.end(),
                                      s.shards[d].begin(),
                                      s.shards[d].begin() + static_cast<std::ptrdiff_t>(copy_len));
                remaining -= copy_len;
            }
        }

        const uint32_t delivered_id = frame.frame_id;
        inflight_.erase(delivered_id);

        // Latest-frame-wins: drop any older incomplete frames once a newer frame finishes.
        bool dropped = false;
        uint32_t dropped_id = 0;
        PruneOlderThan(delivered_id, dropped, dropped_id);
        if (dropped && (res.frame.frame_flags & proto::kVideoFlagIdr) == 0) {
            // An earlier P-frame was lost; signal host to refresh unless this frame is already an IDR.
            res.request_idr = true;
            res.dropped_frame_id = dropped_id;
        }

        has_delivered_ = true;
        last_delivered_frame_id_ = delivered_id;
    }

    return res;
}

} // namespace nn::net
