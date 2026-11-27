#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

namespace nn::fec {

inline constexpr size_t kMaxDataShards = 32;
inline constexpr size_t kMaxParityShards = 8;

// Systematic Cauchy Reed-Solomon FEC over GF(2^8) (primitive polynomial 0x11D).
// Any subset of `data_shards` received shards out of `data_shards + parity_shards`
// reconstructs all missing data shards exactly.
class ReedSolomon {
public:
    // Encode `parity_shards` parity blocks of length `shard_size` from `data_shards` blocks.
    static bool Encode(const std::vector<const uint8_t*>& data_ptrs,
                       size_t shard_size,
                       size_t parity_shards,
                       std::vector<std::vector<uint8_t>>& out_parity);

    // Reconstruct any missing data shards in-place.
    // `shards` has size `data_shards + parity_shards`.
    // `present[i]` indicates whether `shards[i]` holds valid `shard_size` bytes.
    // On success, all `shards[0..data_shards-1]` contain exact original data and `present` is updated.
    static bool Decode(size_t data_shards,
                       size_t parity_shards,
                       size_t shard_size,
                       std::vector<std::vector<uint8_t>>& shards,
                       std::vector<bool>& present);
};

} // namespace nn::fec
