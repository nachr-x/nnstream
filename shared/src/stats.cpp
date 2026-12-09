#include "nnstream/stats.hpp"

#include <algorithm>
#include <vector>

namespace nn::stats {

void RollingStats::Reset() {
    samples_.clear();
    loss_samples_.clear();
    rx_buckets_.clear();
    last_frame_ts_us_ = 0;
    smoothed_rtt_ms_ = 0.0;
    fec_recovered_stripes_ = 0;
    dropped_frames_ = 0;
    has_loss_samples_ = false;
}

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

void RollingStats::RecordUdpRxBytes(uint64_t now_us, size_t bytes) {
    if (bytes == 0) {
        return;
    }
    const uint64_t bucket_ts = (now_us / kRxBucketUs) * kRxBucketUs;
    if (!rx_buckets_.empty() && rx_buckets_.back().bucket_ts_us == bucket_ts) {
        rx_buckets_.back().bytes += bytes;
    } else {
        rx_buckets_.push_back(RxBucket{bucket_ts, bytes});
    }
    while (!rx_buckets_.empty() && now_us > rx_buckets_.front().bucket_ts_us + kWindowUs) {
        rx_buckets_.pop_front();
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

void RollingStats::RecordPacketStats(uint64_t now_us,
                                     uint32_t expected_shards,
                                     uint32_t lost_shards,
                                     uint32_t fec_recovered_stripes,
                                     uint32_t dropped_frames) {
    has_loss_samples_ = true;
    loss_samples_.push_back(LossSample{now_us, expected_shards, lost_shards, fec_recovered_stripes, dropped_frames});
    while (!loss_samples_.empty() && now_us > loss_samples_.front().ts_us + kLossWindowUs) {
        loss_samples_.pop_front();
    }
}

StreamStatsSnapshot RollingStats::Snapshot(uint64_t now_us) const {
    StreamStatsSnapshot snap;
    snap.rtt_ms = smoothed_rtt_ms_;

    size_t rx_bytes = 0;
    for (const auto& b : rx_buckets_) {
        if (now_us > b.bucket_ts_us + kWindowUs) {
            continue;
        }
        rx_bytes += b.bytes;
    }
    snap.rx_bitrate_mbps = (static_cast<double>(rx_bytes) * 8.0) / 1e6;
    if (has_loss_samples_) {
        uint64_t sum_expected = 0;
        uint64_t sum_lost = 0;
        uint64_t sum_fec = 0;
        uint64_t sum_dropped = 0;
        for (const auto& s : loss_samples_) {
            if (now_us > s.ts_us + kLossWindowUs) {
                continue;
            }
            sum_expected += s.expected_shards;
            sum_lost += s.lost_shards;
            sum_fec += s.fec_recovered_stripes;
            sum_dropped += s.dropped_frames;
        }
        snap.packet_loss_percent =
            (sum_expected > 0)
                ? std::min(100.0, (100.0 * static_cast<double>(sum_lost)) / static_cast<double>(sum_expected))
                : 0.0;
        snap.fec_recovered_stripes = sum_fec;
        snap.dropped_frames = sum_dropped;
    } else {
        snap.fec_recovered_stripes = fec_recovered_stripes_;
        snap.dropped_frames = dropped_frames_;
    }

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
