#pragma once

#include <cstdint>
#include <deque>

namespace nn::stats {

struct StreamStatsSnapshot {
    double fps = 0.0;
    double bitrate_mbps = 0.0;
    double rx_bitrate_mbps = 0.0;
    double avg_frame_interval_ms = 0.0;
    double p95_frame_interval_ms = 0.0;
    double rtt_ms = 0.0;
    double host_encode_ms = 0.0;
    double decode_ms = 0.0;
    uint64_t fec_recovered_stripes = 0;
    uint64_t dropped_frames = 0;
    double packet_loss_percent = 0.0;
};

class RollingStats {
public:
    void Reset();
    void RecordFrame(uint64_t now_us, size_t frame_bytes, double decode_ms, double host_encode_ms = 0.0);
    void RecordUdpRxBytes(uint64_t now_us, size_t bytes);
    void RecordRtt(double rtt_ms);
    void SetLossCounters(uint64_t fec_recovered_stripes, uint64_t dropped_frames);
    void RecordPacketStats(uint64_t now_us,
                           uint32_t expected_shards,
                           uint32_t lost_shards,
                           uint32_t fec_recovered_stripes,
                           uint32_t dropped_frames);

    StreamStatsSnapshot Snapshot(uint64_t now_us) const;

private:
    struct FrameSample {
        uint64_t ts_us;
        size_t bytes;
        double interval_ms;
        double decode_ms;
        double host_encode_ms;
    };

    struct LossSample {
        uint64_t ts_us;
        uint32_t expected_shards;
        uint32_t lost_shards;
        uint32_t fec_recovered_stripes;
        uint32_t dropped_frames;
    };

    struct RxBucket {
        uint64_t bucket_ts_us;
        size_t bytes;
    };

    static constexpr uint64_t kWindowUs = 1000000ULL;
    static constexpr uint64_t kLossWindowUs = 2000000ULL;
    static constexpr uint64_t kRxBucketUs = 50000ULL;

    std::deque<FrameSample> samples_;
    std::deque<LossSample> loss_samples_;
    std::deque<RxBucket> rx_buckets_;
    uint64_t last_frame_ts_us_ = 0;
    double smoothed_rtt_ms_ = 0.0;
    uint64_t fec_recovered_stripes_ = 0;
    uint64_t dropped_frames_ = 0;
    bool has_loss_samples_ = false;
};

} // namespace nn::stats
