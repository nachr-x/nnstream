#include "nnstream/stats.hpp"

#include <algorithm>
#include <vector>

namespace nn::stats {

void RollingStats::RecordFrame(uint64_t now_us, size_t frame_bytes, double decode_ms, double host_encode_ms) {
    double interval_ms = 0.0;
    if (last_frame_ts_us_ > 0 && now_us >= last_frame_ts_us_) {
        interval_ms = static_cast<double>(now_us - last_frame_ts_us_) / 1000.0;
    }
    last_frame_ts_us_ = now_us;

    samples_.push_back(FrameSample{now_us, frame_bytes, interval_ms, decode_ms, host_encode_ms});
    while (!samples_.empty() && now_us > samples_.front().ts_us + kWindowUs) {
        samples_.pop_front();
    }
}

void RollingStats::RecordRtt(double rtt_ms) {
    if (smoothed_rtt_ms_ == 0.0) {
        smoothed_rtt_ms_ = rtt_ms;
    } else {
        smoothed_rtt_ms_ = smoothed_rtt_ms_ * 0.8 + rtt_ms * 0.2;
    }
}

void RollingStats::SetLossCounters(uint64_t fec_recovered_stripes, uint64_t dropped_frames) {
    fec_recovered_stripes_ = fec_recovered_stripes;
    dropped_frames_ = dropped_frames;
}

StreamStatsSnapshot RollingStats::Snapshot(uint64_t now_us) const {
    StreamStatsSnapshot snap;
    snap.rtt_ms = smoothed_rtt_ms_;
    snap.fec_recovered_stripes = fec_recovered_stripes_;
    snap.dropped_frames = dropped_frames_;

    std::vector<double> intervals;
    intervals.reserve(samples_.size());
    size_t total_bytes = 0;
    double total_decode = 0.0;
    double total_host_encode = 0.0;
    size_t valid_count = 0;

    for (const auto& s : samples_) {
        if (now_us > s.ts_us + kWindowUs) {
            continue;
        }
        total_bytes += s.bytes;
        total_decode += s.decode_ms;
        total_host_encode += s.host_encode_ms;
        if (s.interval_ms > 0.0) {
            intervals.push_back(s.interval_ms);
        }
        ++valid_count;
    }

    if (valid_count == 0) {
        return snap;
    }

    snap.fps = static_cast<double>(valid_count);
    snap.bitrate_mbps = (static_cast<double>(total_bytes) * 8.0) / 1e6;
    snap.decode_ms = total_decode / static_cast<double>(valid_count);
    snap.host_encode_ms = total_host_encode / static_cast<double>(valid_count);

    if (!intervals.empty()) {
        double sum = 0.0;
        for (double v : intervals) {
            sum += v;
        }
        snap.avg_frame_interval_ms = sum / static_cast<double>(intervals.size());
        std::sort(intervals.begin(), intervals.end());
        const size_t p95_idx = std::min<size_t>(intervals.size() - 1,
                                                static_cast<size_t>(intervals.size() * 0.95));
        snap.p95_frame_interval_ms = intervals[p95_idx];
    }

    return snap;
}

} // namespace nn::stats
