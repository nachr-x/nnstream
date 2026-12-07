#include "nnstream/fec.hpp"
#include "nnstream/protocol.hpp"
#include "nnstream/stats.hpp"
#include "nnstream/video_packetizer.hpp"

#include <algorithm>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <numeric>
#include <random>
#include <vector>

#define NN_CHECK(expr)                                                                                      \
    do {                                                                                                    \
        if (!(expr)) {                                                                                      \
            std::cerr << "[FAIL] " << __FILE__ << ":" << __LINE__ << ": " << #expr << "\n";                \
            std::exit(1);                                                                                   \
        }                                                                                                   \
    } while (0)

namespace {

void TestReedSolomonMultiLoss() {
    constexpr size_t kData = 32;
    constexpr size_t kParity = 4;
    constexpr size_t kShardSize = 1360;

    std::mt19937 rng(42);
    std::vector<std::vector<uint8_t>> orig(kData, std::vector<uint8_t>(kShardSize));
    std::vector<const uint8_t*> ptrs;
    for (size_t i = 0; i < kData; ++i) {
        for (auto& b : orig[i]) {
            b = static_cast<uint8_t>(rng() & 0xFFu);
        }
        ptrs.push_back(orig[i].data());
    }

    std::vector<std::vector<uint8_t>> parity;
    NN_CHECK(nn::fec::ReedSolomon::Encode(ptrs, kShardSize, kParity, parity));
    NN_CHECK(parity.size() == kParity);

    // Drop 4 arbitrary shards (3 data + 1 parity -> still recoverable).
    std::vector<std::vector<uint8_t>> shards(kData + kParity);
    std::vector<bool> present(kData + kParity, true);
    for (size_t i = 0; i < kData; ++i) shards[i] = orig[i];
    for (size_t p = 0; p < kParity; ++p) shards[kData + p] = parity[p];

    for (size_t drop_idx : {size_t{0}, size_t{13}, size_t{31}, kData + 2}) {
        shards[drop_idx].clear();
        present[drop_idx] = false;
    }

    NN_CHECK(nn::fec::ReedSolomon::Decode(kData, kParity, kShardSize, shards, present));
    for (size_t i = 0; i < kData; ++i) {
        NN_CHECK(present[i]);
        NN_CHECK(shards[i] == orig[i]);
    }

    // Drop 5 shards (> parity) -> must cleanly fail.
    shards[5].clear();
    present[5] = false;
    shards[6].clear();
    present[6] = false;
    shards[7].clear();
    present[7] = false;
    shards[8].clear();
    present[8] = false;
    shards[9].clear();
    present[9] = false;
    NN_CHECK(!nn::fec::ReedSolomon::Decode(kData, kParity, kShardSize, shards, present));
}

void Test4KFramePacketizeShuffleAndLossRecovery() {
    // Simulate a 320 KB 4K 120Hz 200Mbps HEVC frame (~236 shards across 8 stripes).
    constexpr size_t kFrameSize = 320 * 1024 + 137;
    std::mt19937 rng(1337);
    std::vector<uint8_t> payload(kFrameSize);
    for (auto& b : payload) {
        b = static_cast<uint8_t>(rng() & 0xFFu);
    }

    nn::net::VideoPacketizer packetizer;
    auto t0 = std::chrono::steady_clock::now();
    auto pkt_frame = packetizer.Packetize(
        /*frame_id=*/100,
        payload.data(),
        payload.size(),
        /*capture_ts_us=*/987654321ULL,
        nn::proto::kVideoFlagIdr | nn::proto::kVideoFlagHdr10,
        nn::proto::CodecType::Hevc10BitHdr,
        /*fec_percent=*/10,
        /*target_bitrate_kbps=*/200000,
        /*target_fps=*/120);
    auto t1 = std::chrono::steady_clock::now();
    const double encode_ms =
        std::chrono::duration<double, std::milli>(t1 - t0).count();

    NN_CHECK(pkt_frame.datagrams.size() > 240);

    // Drop 2 data packets from each stripe and shuffle delivery order.
    std::vector<size_t> order(pkt_frame.datagrams.size());
    std::iota(order.begin(), order.end(), 0);

    std::vector<nn::net::EncodedDatagram> delivered;
    std::vector<int> dropped_per_stripe(16, 0);
    for (const auto& dg : pkt_frame.datagrams) {
        nn::proto::VideoPacketHeader vh{};
        std::memcpy(&vh, dg.bytes.data() + sizeof(nn::proto::UdpHeader), sizeof(vh));
        if (vh.shard_idx < vh.data_shards && dropped_per_stripe[vh.stripe_idx] < 2) {
            ++dropped_per_stripe[vh.stripe_idx];
            continue;
        }
        delivered.push_back(dg);
    }
    std::shuffle(delivered.begin(), delivered.end(), rng);

    nn::net::VideoDepacketizer depacketizer;
    nn::net::DepacketizerResult final_res;
    uint32_t total_expected = 0;
    uint32_t total_lost = 0;
    uint32_t total_fec_stripes = 0;
    auto d0 = std::chrono::steady_clock::now();
    for (const auto& dg : delivered) {
        auto r = depacketizer.PushDatagram(dg.bytes.data(), dg.bytes.size());
        total_expected += r.expected_data_shards;
        total_lost += r.lost_data_shards;
        total_fec_stripes += r.fec_recovered_stripes;
        if (r.frame_ready) {
            final_res = std::move(r);
            break;
        }
    }
    auto d1 = std::chrono::steady_clock::now();
    const double decode_ms =
        std::chrono::duration<double, std::milli>(d1 - d0).count();

    NN_CHECK(final_res.frame_ready);
    NN_CHECK(final_res.frame.frame_id == 100);
    NN_CHECK(final_res.frame.capture_ts_us == 987654321ULL);
    NN_CHECK(final_res.frame.recovered_by_fec);
    NN_CHECK(final_res.frame.data == payload);
    NN_CHECK(depacketizer.FecRecoveredStripes() > 0);
    NN_CHECK(total_expected > 0);
    NN_CHECK(total_lost > 0);
    NN_CHECK(total_fec_stripes > 0);

    std::cout << "[PASS] 320KB 4K frame RS-FEC packetize=" << encode_ms
              << "ms, shuffled+loss depacketize=" << decode_ms
              << "ms (recovered stripes=" << depacketizer.FecRecoveredStripes() << ")\n";
}

void TestLatestFrameWinsAndStaleEviction() {
    nn::net::VideoPacketizer packetizer;
    nn::net::VideoDepacketizer depacketizer(/*max_inflight=*/2);

    std::vector<uint8_t> f1(4000, 0x11);
    std::vector<uint8_t> f2(4000, 0x22);
    std::vector<uint8_t> f3(4000, 0x33);
    std::vector<uint8_t> f4(4000, 0x44);
    std::vector<uint8_t> f5(4000, 0x55);

    auto p1 = packetizer.Packetize(1, f1.data(), f1.size(), 1000, nn::proto::kVideoFlagIdr,
                                   nn::proto::CodecType::Hevc8Bit, 0, 200000, 120);
    auto p2 = packetizer.Packetize(2, f2.data(), f2.size(), 9333, 0,
                                   nn::proto::CodecType::Hevc8Bit, 0, 200000, 120);
    auto p3 = packetizer.Packetize(3, f3.data(), f3.size(), 17666, 0,
                                   nn::proto::CodecType::Hevc8Bit, 0, 200000, 120);
    auto p4 = packetizer.Packetize(4, f4.data(), f4.size(), 25999, 0,
                                   nn::proto::CodecType::Hevc8Bit, 0, 200000, 120);
    auto p5 = packetizer.Packetize(5, f5.data(), f5.size(), 34332, nn::proto::kVideoFlagIdr,
                                   nn::proto::CodecType::Hevc8Bit, 0, 200000, 120);

    // Deliver IDR frame 1 cleanly.
    nn::net::DepacketizerResult res;
    for (const auto& dg : p1.datagrams) {
        res = depacketizer.PushDatagram(dg.bytes.data(), dg.bytes.size());
    }
    NN_CHECK(res.frame_ready);
    NN_CHECK(res.frame.frame_id == 1);
    NN_CHECK(!depacketizer.AwaitingIdr());

    // Deliver only partial frame 2 (P-frame), then complete frame 3 (P-frame).
    NN_CHECK(!depacketizer.PushDatagram(p2.datagrams[0].bytes.data(), p2.datagrams[0].bytes.size()).frame_ready);
    for (const auto& dg : p3.datagrams) {
        res = depacketizer.PushDatagram(dg.bytes.data(), dg.bytes.size());
    }
    NN_CHECK(!res.frame_ready);
    NN_CHECK(res.request_idr);
    NN_CHECK(depacketizer.AwaitingIdr());
    NN_CHECK(depacketizer.DroppedFrames() == 1);

    // Subsequent P-frame 4 is gated while awaiting IDR.
    for (const auto& dg : p4.datagrams) {
        res = depacketizer.PushDatagram(dg.bytes.data(), dg.bytes.size());
    }
    NN_CHECK(!res.frame_ready);
    NN_CHECK(res.request_idr);
    NN_CHECK(depacketizer.AwaitingIdr());

    // IDR frame 5 clears the awaiting-IDR gate and recovers output.
    for (const auto& dg : p5.datagrams) {
        res = depacketizer.PushDatagram(dg.bytes.data(), dg.bytes.size());
    }
    NN_CHECK(res.frame_ready);
    NN_CHECK(res.frame.frame_id == 5);
    NN_CHECK(!depacketizer.AwaitingIdr());
}

void TestWholeFrameGapTriggersIdrGateAndRecovery() {
    nn::net::VideoPacketizer packetizer;
    nn::net::VideoDepacketizer depacketizer;

    std::vector<uint8_t> f1(4000, 0x10);
    std::vector<uint8_t> f3(4000, 0x30);
    std::vector<uint8_t> f4(4000, 0x40);

    auto p1 = packetizer.Packetize(1, f1.data(), f1.size(), 1000, nn::proto::kVideoFlagIdr,
                                   nn::proto::CodecType::Hevc8Bit, 0, 200000, 60);
    auto p3 = packetizer.Packetize(3, f3.data(), f3.size(), 34333, 0,
                                   nn::proto::CodecType::Hevc8Bit, 0, 200000, 60);
    auto p4 = packetizer.Packetize(4, f4.data(), f4.size(), 51000, nn::proto::kVideoFlagIdr,
                                   nn::proto::CodecType::Hevc8Bit, 0, 200000, 60);

    nn::net::DepacketizerResult res;
    for (const auto& dg : p1.datagrams) {
        res = depacketizer.PushDatagram(dg.bytes.data(), dg.bytes.size());
    }
    NN_CHECK(res.frame_ready);

    // Frame 2 is completely lost (0 packets arrived); P-frame 3 must trigger the IDR gate.
    for (const auto& dg : p3.datagrams) {
        res = depacketizer.PushDatagram(dg.bytes.data(), dg.bytes.size());
    }
    NN_CHECK(!res.frame_ready);
    NN_CHECK(res.request_idr);
    NN_CHECK(depacketizer.AwaitingIdr());
    NN_CHECK(depacketizer.DroppedFrames() == 1);

    // IDR frame 4 recovers immediately.
    for (const auto& dg : p4.datagrams) {
        res = depacketizer.PushDatagram(dg.bytes.data(), dg.bytes.size());
    }
    NN_CHECK(res.frame_ready);
    NN_CHECK(res.frame.frame_id == 4);
    NN_CHECK(!depacketizer.AwaitingIdr());
}

void TestPacingWindowSmoothing() {
    nn::net::VideoPacketizer packetizer;

    std::vector<uint8_t> small_payload(8 * 1024, 0xAA);
    auto small_pkt = packetizer.Packetize(1, small_payload.data(), small_payload.size(), 1000, 0,
                                          nn::proto::CodecType::Hevc8Bit, 10, 200000, 60);
    NN_CHECK(small_pkt.datagrams.size() <= 24);
    NN_CHECK(small_pkt.pacing_interval_us == 0);

    std::vector<uint8_t> large_idr(800 * 1024, 0xBB);
    auto large_pkt = packetizer.Packetize(2, large_idr.data(), large_idr.size(), 17666, nn::proto::kVideoFlagIdr,
                                          nn::proto::CodecType::Hevc8Bit, 10, 200000, 60);
    NN_CHECK(large_pkt.datagrams.size() > 24);
    NN_CHECK(large_pkt.pacing_interval_us >= 11);
    NN_CHECK(large_pkt.pacing_interval_us * large_pkt.datagrams.size() <= 8333);
}

void TestRollingStats() {
    nn::stats::RollingStats stats;
    for (int i = 0; i < 120; ++i) {
        stats.RecordFrame(1000000ULL + static_cast<uint64_t>(i) * 8333ULL, 208333, 2.5);
    }
    stats.RecordRtt(0.8);
    const uint64_t t0 = 1000000ULL + 119ULL * 8333ULL;
    stats.RecordPacketStats(t0, 200, 5, 2, 1);
    auto snap = stats.Snapshot(t0);
    NN_CHECK(snap.fps >= 119.0);
    NN_CHECK(snap.bitrate_mbps > 190.0 && snap.bitrate_mbps < 210.0);
    NN_CHECK(snap.avg_frame_interval_ms > 8.0 && snap.avg_frame_interval_ms < 8.6);
    NN_CHECK(snap.rtt_ms > 0.7 && snap.rtt_ms < 0.9);
    NN_CHECK(snap.packet_loss_percent > 2.49 && snap.packet_loss_percent < 2.51);
    NN_CHECK(snap.fec_recovered_stripes == 2);
    NN_CHECK(snap.dropped_frames == 1);

    auto expired_snap = stats.Snapshot(t0 + 2500000ULL);
    NN_CHECK(expired_snap.packet_loss_percent == 0.0);
    NN_CHECK(expired_snap.fec_recovered_stripes == 0);
    NN_CHECK(expired_snap.dropped_frames == 0);
}

void TestMtuAutoSizingAndCustomShardPayload() {
    NN_CHECK(nn::net::ComputeVideoShardPayloadForMtu(0) == nn::proto::kVideoShardPayloadSize);
    NN_CHECK(nn::net::ComputeVideoShardPayloadForMtu(1500) == 1360);
    NN_CHECK(nn::net::ComputeVideoShardPayloadForMtu(9000) == 1360);
    NN_CHECK(nn::net::ComputeVideoShardPayloadForMtu(1420) == 1340);
    NN_CHECK(nn::net::ComputeVideoShardPayloadForMtu(1280) == 1200);

    std::mt19937 rng(2026);
    std::vector<uint8_t> payload(64 * 1024 + 73);
    for (auto& b : payload) b = static_cast<uint8_t>(rng() & 0xFFu);

    const uint16_t wg_shard = nn::net::ComputeVideoShardPayloadForMtu(1420);
    nn::net::VideoPacketizer packetizer;
    auto pkt = packetizer.Packetize(
        42, payload.data(), payload.size(), 123456ULL, nn::proto::kVideoFlagIdr,
        nn::proto::CodecType::Hevc8Bit, 10, 20000, 60, 150, wg_shard);
    NN_CHECK(!pkt.datagrams.empty());
    for (const auto& dg : pkt.datagrams) {
        // Ensure inner IPv4+UDP datagram stays strictly within WireGuard 1420B MTU.
        NN_CHECK(dg.bytes.size() + 28 <= 1420);
    }

    nn::net::VideoDepacketizer depacketizer;
    nn::net::DepacketizerResult res;
    for (size_t i = 0; i < pkt.datagrams.size(); ++i) {
        if (i == 1) continue; // Drop 1 data packet to exercise RS-FEC recovery with custom shard size.
        auto r = depacketizer.PushDatagram(pkt.datagrams[i].bytes.data(), pkt.datagrams[i].bytes.size());
        if (r.frame_ready) {
            res = std::move(r);
            break;
        }
    }
    NN_CHECK(res.frame_ready);
    NN_CHECK(res.frame.recovered_by_fec);
    NN_CHECK(res.frame.data == payload);
}

void TestProtocolWireStructSizes() {
    static_assert(sizeof(nn::proto::CursorShapeHeader) == 12, "CursorShapeHeader size must remain 12 bytes");
    static_assert(sizeof(nn::proto::CursorPositionSync) == 8, "CursorPositionSync size must be 8 bytes");
    NN_CHECK(sizeof(nn::proto::CursorShapeHeader) == 12);
    NN_CHECK(sizeof(nn::proto::CursorPositionSync) == 8);
}

} // namespace

int main() {
    TestReedSolomonMultiLoss();
    Test4KFramePacketizeShuffleAndLossRecovery();
    TestLatestFrameWinsAndStaleEviction();
    TestWholeFrameGapTriggersIdrGateAndRecovery();
    TestPacingWindowSmoothing();
    TestRollingStats();
    TestMtuAutoSizingAndCustomShardPayload();
    TestProtocolWireStructSizes();
    std::cout << "All nnStream shared tests passed!\n";
    return 0;
}
