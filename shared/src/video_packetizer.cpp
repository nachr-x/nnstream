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

uint16_t ComputeEffectiveVideoShardPayload(uint32_t host_route_mtu,
                                           uint16_t client_mtu,
                                           uint32_t target_bitrate_kbps) {
    constexpr uint32_t kLowBitrateThresholdKbps = 60000u;
    constexpr uint32_t kSafeTunnelMtu = 1280u;

    uint32_t effective_mtu = (host_route_mtu >= 576u) ? host_route_mtu : 1500u;
    if (client_mtu >= 576u) {
        effective_mtu = std::min<uint32_t>(effective_mtu, client_mtu);
    }
    if (target_bitrate_kbps > 0 && target_bitrate_kbps < kLowBitrateThresholdKbps) {
        effective_mtu = std::min<uint32_t>(effective_mtu, kSafeTunnelMtu);
    }
    return ComputeVideoShardPayloadForMtu(effective_mtu);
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
    std::vector<std::vector<EncodedDatagram>> stripe_datagrams(stripe_count);
    size_t total_datagrams = 0;
    size_t max_shards_in_stripe = 0;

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

        auto& cur_stripe = stripe_datagrams[s];
        cur_stripe.reserve(k + parity_count);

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
            cur_stripe.push_back(std::move(dg));
        };

        for (size_t d = 0; d < k; ++d) {
            emit_shard(static_cast<uint8_t>(d), stripe_ptrs[d]);
        }
        for (size_t p = 0; p < parity_count; ++p) {
            emit_shard(static_cast<uint8_t>(k + p), parity_bufs[p].data());
        }

        total_datagrams += cur_stripe.size();
        max_shards_in_stripe = std::max(max_shards_in_stripe, cur_stripe.size());
    }

    // Cross-stripe interleaving: spread shards from every stripe evenly across the frame
    // transmission window so a short contiguous burst loss hits different FEC stripes instead
    // of exhausting a single stripe's parity budget. Shorter tail stripes use proportional
    // round spacing across [0, max_shards_in_stripe - 1] for equal burst protection.
    if (stripe_count == 1) {
        out.datagrams = std::move(stripe_datagrams[0]);
    } else {
        std::vector<std::vector<EncodedDatagram>> rounds(max_shards_in_stripe);
        for (size_t s = 0; s < stripe_count; ++s) {
            auto& cur = stripe_datagrams[s];
            const size_t n_s = cur.size();
            for (size_t j = 0; j < n_s; ++j) {
                const size_t r = (j * max_shards_in_stripe) / n_s;
                rounds[r].push_back(std::move(cur[j]));
            }
        }
        out.datagrams.reserve(total_datagrams);
        for (auto& round : rounds) {
            for (auto& dg : round) {
                out.datagrams.push_back(std::move(dg));
            }
        }
    }

    // Smooth UDP pacing:
    // - High-bitrate LAN (>= 60 Mbps): small frames (<= 24 packets) blast immediately; larger frames
    //   pace at ~3x target wire rate (100..900 Mbps, including ~42B Eth/IP/UDP overhead) with a strict
    //   80% frame-budget hard cap so 4K/5K@120Hz 600-750KB frames avoid 1.6+ Gbps micro-bursts AND
    //   still finish cleanly within 1 frame budget (<= 6.6ms @ 120Hz) without backing up the send queue.
    // - Low-bitrate WAN/VPN (< 60 Mbps): start smoothing above 8 packets and strictly honor the ~1.5x
    //   target wire-rate cap (including ~60B IP/UDP/WireGuard header overhead) for ALL frames (including
    //   large scene-cut P-frames and 150-200KB IDRs), allowing multi-frame spread up to 2.5x frame budget
    //   so large frames never spike to 60-85 Mbps and trip VPS/ISP rate policers.
    constexpr uint32_t kLowBitrateThresholdKbps = 60000u;
    constexpr uint64_t kLanWireOverheadBytesPerPacket = 42ULL;
    constexpr uint64_t kWanWireOverheadBytesPerPacket = 60ULL;
    const bool low_bitrate_mode = (target_bitrate_kbps > 0 && target_bitrate_kbps < kLowBitrateThresholdKbps);
    const size_t min_paced_packets = low_bitrate_mode ? 8u : 24u;

    if (out.datagrams.size() > min_paced_packets && target_fps > 0) {
        const uint32_t frame_budget_us = 1000000u / target_fps;
        if (low_bitrate_mode) {
            const uint32_t max_burst_window_us = (frame_budget_us * 250u) / 100u; // Hard cap: 2.5x frame budget
            const uint32_t by_max_window = max_burst_window_us / static_cast<uint32_t>(out.datagrams.size());
            const uint64_t burst_kbps = std::clamp<uint64_t>(
                static_cast<uint64_t>(target_bitrate_kbps) * 3ULL / 2ULL,
                12000ULL,
                100000ULL);
            uint64_t total_wire_bytes = 0;
            for (const auto& dg : out.datagrams) {
                total_wire_bytes += dg.bytes.size() + kWanWireOverheadBytesPerPacket;
            }
            const uint64_t avg_wire_bits =
                (total_wire_bytes * 8ULL) / static_cast<uint64_t>(out.datagrams.size());
            const uint32_t target_burst_us = static_cast<uint32_t>(
                std::max<uint64_t>(1ULL, (avg_wire_bits * 1000ULL) / burst_kbps));
            out.pacing_interval_us = std::min(by_max_window, target_burst_us);
        } else {
            const uint32_t max_window_us = (frame_budget_us * 80u) / 100u; // Hard cap: 80% frame budget
            const uint32_t by_window = max_window_us / static_cast<uint32_t>(out.datagrams.size());
            const uint64_t burst_kbps = std::clamp<uint64_t>(
                static_cast<uint64_t>(target_bitrate_kbps) * 3ULL,
                100000ULL,
                900000ULL);
            uint64_t total_wire_bytes = 0;
            for (const auto& dg : out.datagrams) {
                total_wire_bytes += dg.bytes.size() + kLanWireOverheadBytesPerPacket;
            }
            const uint64_t avg_wire_bits =
                (total_wire_bytes * 8ULL) / static_cast<uint64_t>(out.datagrams.size());
            const uint32_t target_burst_us = static_cast<uint32_t>(
                std::max<uint64_t>(1ULL, (avg_wire_bits * 1000ULL) / burst_kbps));
            out.pacing_interval_us = std::min(by_window, target_burst_us);
        }
    } else {
        out.pacing_interval_us = 0;
    }

    return out;
}

VideoDepacketizer::VideoDepacketizer(uint32_t max_inflight_frames)
    : max_inflight_frames_(std::max<uint32_t>(1, max_inflight_frames)) {}

void VideoDepacketizer::Reset() {
    has_delivered_ = false;
    awaiting_idr_ = false;
    last_delivered_frame_id_ = 0;
    highest_seen_frame_id_ = 0;
    last_frame_data_shards_ = 0;
    fec_recovered_stripes_ = 0;
    dropped_frames_ = 0;
    inflight_.clear();
}

void VideoDepacketizer::PruneOlderThan(uint32_t min_frame_id,
                                       bool& out_dropped,
                                       bool& out_pruned_idr,
                                       uint32_t& out_dropped_id,
                                       uint32_t& out_expected_shards,
                                       uint32_t& out_lost_shards,
                                       uint32_t& out_dropped_frames) {
    for (auto it = inflight_.begin(); it != inflight_.end();) {
        if (it->first < min_frame_id) {
            const FrameState& f = it->second;
            out_dropped = true;
            if ((f.frame_flags & proto::kVideoFlagIdr) != 0) {
                out_pruned_idr = true;
            }
            out_dropped_id = std::max(out_dropped_id, it->first);
            ++dropped_frames_;
            ++out_dropped_frames;

            uint16_t sample_shard_bytes = 0;
            for (const auto& s : f.stripes) {
                if (s.shard_bytes > 0) {
                    sample_shard_bytes = s.shard_bytes;
                    break;
                }
            }
            const uint32_t est_total_shards =
                (sample_shard_bytes > 0 && f.frame_byte_size > 0)
                    ? static_cast<uint32_t>((f.frame_byte_size + sample_shard_bytes - 1) / sample_shard_bytes)
                    : std::max<uint32_t>(1u, last_frame_data_shards_);
            const uint32_t est_per_stripe =
                std::max<uint32_t>(1u, est_total_shards / std::max<uint32_t>(1u, f.stripe_count));

            for (const auto& s : f.stripes) {
                if (s.completed) {
                    continue;
                }
                if (s.data_shards > 0) {
                    const uint32_t got_data = std::min<uint32_t>(s.received_count, s.data_shards);
                    out_expected_shards += s.data_shards;
                    out_lost_shards += (s.data_shards > got_data) ? (s.data_shards - got_data) : 0u;
                } else {
                    out_expected_shards += est_per_stripe;
                    out_lost_shards += est_per_stripe;
                }
            }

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

    // While waiting for an IDR keyframe after a broken chain, ignore subsequent P-frames BEFORE
    // advancing highest_seen_frame_id_ / pruning so useless P-frames never evict an in-flight IDR.
    const bool shard_is_idr = (vh.frame_flags & proto::kVideoFlagIdr) != 0;
    if (awaiting_idr_ && !shard_is_idr) {
        res.request_idr = true;
        res.idr_reason = IdrRequestReason::AwaitingIdr;
        res.dropped_frame_id = last_delivered_frame_id_;
        return res;
    }

    if (vh.frame_id > highest_seen_frame_id_) {
        highest_seen_frame_id_ = vh.frame_id;
        if (highest_seen_frame_id_ > max_inflight_frames_) {
            const uint32_t min_keep = highest_seen_frame_id_ - max_inflight_frames_ + 1;
            bool dropped = false;
            bool pruned_idr = false;
            uint32_t dropped_id = 0;
            uint32_t pruned_expected = 0;
            uint32_t pruned_lost = 0;
            uint32_t pruned_dropped_frames = 0;
            PruneOlderThan(min_keep, dropped, pruned_idr, dropped_id, pruned_expected, pruned_lost, pruned_dropped_frames);
            res.expected_data_shards += pruned_expected;
            res.lost_data_shards += pruned_lost;
            res.dropped_frames += pruned_dropped_frames;
            if (pruned_idr) {
                res.pruned_idr = true;
            }
            if (dropped) {
                awaiting_idr_ = true;
                res.request_idr = true;
                res.idr_reason = IdrRequestReason::Prune;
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
        uint32_t missing_data = 0;
        for (size_t i = 0; i < stripe.data_shards; ++i) {
            if (!stripe.present[i]) {
                ++missing_data;
            }
        }
        if (missing_data > 0) {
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
            ++res.fec_recovered_stripes;
        }
        res.expected_data_shards += stripe.data_shards;
        res.lost_data_shards += missing_data;
        stripe.completed = true;
        ++frame.completed_stripes;
    }

    if (frame.completed_stripes == frame.stripe_count) {
        const uint32_t delivered_id = frame.frame_id;
        const bool is_idr = (frame.frame_flags & proto::kVideoFlagIdr) != 0;
        const bool has_gap = has_delivered_ && (delivered_id > last_delivered_frame_id_ + 1);
        uint32_t frame_data_shards = 0;
        for (const auto& s : frame.stripes) {
            frame_data_shards += s.data_shards;
        }
        last_frame_data_shards_ = frame_data_shards;

        // Latest-frame-wins: drop any older incomplete frames once a newer frame finishes.
        bool dropped = false;
        bool pruned_idr = false;
        uint32_t dropped_id = 0;
        uint32_t pruned_expected = 0;
        uint32_t pruned_lost = 0;
        uint32_t pruned_dropped_frames = 0;
        PruneOlderThan(delivered_id, dropped, pruned_idr, dropped_id, pruned_expected, pruned_lost, pruned_dropped_frames);
        res.expected_data_shards += pruned_expected;
        res.lost_data_shards += pruned_lost;
        res.dropped_frames += pruned_dropped_frames;
        if (pruned_idr) {
            res.pruned_idr = true;
        }

        if (!is_idr && (!has_delivered_ || dropped || has_gap)) {
            if (!dropped && has_gap) {
                const uint32_t missing_frames =
                    std::min<uint32_t>(delivered_id - last_delivered_frame_id_ - 1u, 10u);
                const uint32_t est_shards = std::max<uint32_t>(1u, frame_data_shards);
                dropped_frames_ += missing_frames;
                res.dropped_frames += missing_frames;
                res.expected_data_shards += missing_frames * est_shards;
                res.lost_data_shards += missing_frames * est_shards;
            }
            awaiting_idr_ = true;
            res.frame_ready = false;
            res.request_idr = true;
            res.idr_reason = dropped ? IdrRequestReason::Prune : IdrRequestReason::FrameGap;
            res.dropped_frame_id = dropped ? dropped_id : (has_gap ? (delivered_id - 1) : delivered_id);
            inflight_.erase(delivered_id);
            has_delivered_ = true;
            last_delivered_frame_id_ = delivered_id;
            return res;
        }

        if (is_idr) {
            awaiting_idr_ = false;
        }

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

        inflight_.erase(delivered_id);
        has_delivered_ = true;
        last_delivered_frame_id_ = delivered_id;
    }

    return res;
}

} // namespace nn::net
