#pragma once

#include <cstdint>
#include <deque>

namespace nn::stats {

struct StreamStatsSnapshot {
    double fps = 0.0;
    double bitrate_mbps = 0.0;
    double avg_frame_interval_ms = 0.0;
    double p95_frame_interval_ms = 0.0;
    double rtt_ms = 0.0;
    double host_encode_ms = 0.0;
    double decode_ms = 0.0;
    uint64_t fec_recovered_stripes = 0;
    uint64_t dropped_frames = 0;
};

class RollingStats {
public:
    void RecordFrame(uint64_t now_us, size_t frame_bytes, double decode_ms, double host_encode_ms = 0.0);
    void RecordRtt(double rtt_ms);
    void SetLossCounters(uint64_t fec_recovered_stripes, uint64_t dropped_frames);

    StreamStatsSnapshot Snapshot(uint64_t now_us) const;

private:
    struct FrameSample {
        uint64_t ts_us;
        size_t bytes;
        double interval_ms;
        double decode_ms;
        double host_encode_ms;
    };

    static constexpr uint64_t kWindowUs = 1000000ULL;

    std::deque<FrameSample> samples_;
    uint64_t last_frame_ts_us_ = 0;
    double smoothed_rtt_ms_ = 0.0;
    uint64_t fec_recovered_stripes_ = 0;
    uint64_t dropped_frames_ = 0;
};

} // namespace nn::stats
