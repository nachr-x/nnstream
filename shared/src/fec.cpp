#include "nnstream/fec.hpp"

#include <algorithm>
#include <array>
#include <cstring>

#if defined(__ARM_NEON) || defined(__aarch64__)
#include <arm_neon.h>
#define NN_FEC_USE_NEON 1
#elif defined(__SSSE3__) || defined(_M_X64) || defined(_M_AMD64)
#include <tmmintrin.h>
#define NN_FEC_USE_SSSE3 1
#endif

namespace nn::fec {

namespace {

struct Gf256Tables {
    std::array<uint8_t, 512> exp{};
    std::array<uint8_t, 256> log{};
    std::array<std::array<uint8_t, 256>, 256> mul{};
    std::array<uint8_t, 256> inv{};
    // Split 4-bit nibble lookup tables for 16-byte SIMD GF(2^8) multiplication.
    alignas(16) std::array<std::array<uint8_t, 16>, 256> mul_lo{};
    alignas(16) std::array<std::array<uint8_t, 16>, 256> mul_hi{};

    Gf256Tables() {
        uint16_t x = 1;
        for (int i = 0; i < 255; ++i) {
            exp[i] = static_cast<uint8_t>(x);
            exp[i + 255] = static_cast<uint8_t>(x);
            log[x] = static_cast<uint8_t>(i);
            x <<= 1;
            if (x & 0x100u) {
                x ^= 0x11Du;
            }
        }
        log[0] = 0;
        inv[0] = 0;
        for (int a = 1; a < 256; ++a) {
            inv[a] = exp[255 - log[a]];
        }
        for (int a = 0; a < 256; ++a) {
            for (int b = 0; b < 256; ++b) {
                if (a == 0 || b == 0) {
                    mul[a][b] = 0;
                } else {
                    mul[a][b] = exp[static_cast<size_t>(log[a]) + static_cast<size_t>(log[b])];
                }
            }
            for (int n = 0; n < 16; ++n) {
                mul_lo[a][n] = mul[a][n];
                mul_hi[a][n] = mul[a][n << 4];
            }
        }
    }
};

const Gf256Tables& Tables() {
    static const Gf256Tables kTables;
    return kTables;
}

// Cauchy parity matrix element M[p][d] = inv((data_shards + p) ^ d).
// Since (data_shards + p) != d for all p >= 0, d < data_shards (and total <= 255),
// every square submatrix of the combined [I_k ; M] matrix is guaranteed invertible.
inline uint8_t CauchyElem(size_t data_shards, size_t parity_row, size_t data_col) {
    const auto& t = Tables();
    const uint8_t denom = static_cast<uint8_t>((data_shards + parity_row) ^ data_col);
    return t.inv[denom];
}

inline void MulAdd(uint8_t* dst, const uint8_t* src, uint8_t coeff, size_t len) {
    if (coeff == 0) {
        return;
    }
    size_t i = 0;
    if (coeff == 1) {
#if defined(NN_FEC_USE_NEON)
        for (; i + 16 <= len; i += 16) {
            uint8x16_t d = vld1q_u8(dst + i);
            uint8x16_t s = vld1q_u8(src + i);
            vst1q_u8(dst + i, veorq_u8(d, s));
        }
#elif defined(NN_FEC_USE_SSSE3)
        for (; i + 16 <= len; i += 16) {
            __m128i d = _mm_loadu_si128(reinterpret_cast<const __m128i*>(dst + i));
            __m128i s = _mm_loadu_si128(reinterpret_cast<const __m128i*>(src + i));
            _mm_storeu_si128(reinterpret_cast<__m128i*>(dst + i), _mm_xor_si128(d, s));
        }
#endif
        for (; i < len; ++i) {
            dst[i] ^= src[i];
        }
        return;
    }

    const auto& t = Tables();
#if defined(NN_FEC_USE_NEON)
    const uint8x16_t tbl_lo = vld1q_u8(t.mul_lo[coeff].data());
    const uint8x16_t tbl_hi = vld1q_u8(t.mul_hi[coeff].data());
    const uint8x16_t mask_0f = vdupq_n_u8(0x0F);
    for (; i + 16 <= len; i += 16) {
        uint8x16_t s = vld1q_u8(src + i);
        uint8x16_t d = vld1q_u8(dst + i);
        uint8x16_t lo = vqtbl1q_u8(tbl_lo, vandq_u8(s, mask_0f));
        uint8x16_t hi = vqtbl1q_u8(tbl_hi, vshrq_n_u8(s, 4));
        vst1q_u8(dst + i, veorq_u8(d, veorq_u8(lo, hi)));
    }
#elif defined(NN_FEC_USE_SSSE3)
    const __m128i tbl_lo = _mm_load_si128(reinterpret_cast<const __m128i*>(t.mul_lo[coeff].data()));
    const __m128i tbl_hi = _mm_load_si128(reinterpret_cast<const __m128i*>(t.mul_hi[coeff].data()));
    const __m128i mask_0f = _mm_set1_epi8(0x0F);
    for (; i + 16 <= len; i += 16) {
        __m128i s = _mm_loadu_si128(reinterpret_cast<const __m128i*>(src + i));
        __m128i d = _mm_loadu_si128(reinterpret_cast<const __m128i*>(dst + i));
        __m128i lo = _mm_shuffle_epi8(tbl_lo, _mm_and_si128(s, mask_0f));
        __m128i hi = _mm_shuffle_epi8(tbl_hi, _mm_and_si128(_mm_srli_epi16(s, 4), mask_0f));
        _mm_storeu_si128(reinterpret_cast<__m128i*>(dst + i), _mm_xor_si128(d, _mm_xor_si128(lo, hi)));
    }
#endif
    const auto& row = t.mul[coeff];
    for (; i < len; ++i) {
        dst[i] ^= row[src[i]];
    }
}

bool InvertMatrix(std::vector<uint8_t>& mat, size_t n) {
    const auto& t = Tables();
    std::vector<uint8_t> inv(n * n, 0);
    for (size_t i = 0; i < n; ++i) {
        inv[i * n + i] = 1;
    }

    for (size_t col = 0; col < n; ++col) {
        size_t pivot = col;
        while (pivot < n && mat[pivot * n + col] == 0) {
            ++pivot;
        }
        if (pivot == n) {
            return false;
        }
        if (pivot != col) {
            for (size_t j = 0; j < n; ++j) {
                std::swap(mat[col * n + j], mat[pivot * n + j]);
                std::swap(inv[col * n + j], inv[pivot * n + j]);
            }
        }

        const uint8_t scale = t.inv[mat[col * n + col]];
        if (scale != 1) {
            for (size_t j = 0; j < n; ++j) {
                mat[col * n + j] = t.mul[mat[col * n + j]][scale];
                inv[col * n + j] = t.mul[inv[col * n + j]][scale];
            }
        }

        for (size_t row = 0; row < n; ++row) {
            if (row == col) {
                continue;
            }
            const uint8_t factor = mat[row * n + col];
            if (factor == 0) {
                continue;
            }
            for (size_t j = 0; j < n; ++j) {
                mat[row * n + j] ^= t.mul[factor][mat[col * n + j]];
                inv[row * n + j] ^= t.mul[factor][inv[col * n + j]];
            }
        }
    }

    mat.swap(inv);
    return true;
}

} // namespace

bool ReedSolomon::Encode(const std::vector<const uint8_t*>& data_ptrs,
                         size_t shard_size,
                         size_t parity_shards,
                         std::vector<std::vector<uint8_t>>& out_parity) {
    const size_t k = data_ptrs.size();
    if (k == 0 || k > kMaxDataShards || parity_shards > kMaxParityShards || shard_size == 0) {
        return false;
    }

    out_parity.resize(parity_shards);
    for (size_t p = 0; p < parity_shards; ++p) {
        out_parity[p].assign(shard_size, 0);
        for (size_t d = 0; d < k; ++d) {
            const uint8_t coeff = CauchyElem(k, p, d);
            MulAdd(out_parity[p].data(), data_ptrs[d], coeff, shard_size);
        }
    }
    return true;
}

bool ReedSolomon::Decode(size_t data_shards,
                         size_t parity_shards,
                         size_t shard_size,
                         std::vector<std::vector<uint8_t>>& shards,
                         std::vector<bool>& present) {
    const size_t total = data_shards + parity_shards;
    if (data_shards == 0 || data_shards > kMaxDataShards || parity_shards > kMaxParityShards ||
        shard_size == 0 || shards.size() != total || present.size() != total) {
        return false;
    }

    bool all_data_present = true;
    for (size_t i = 0; i < data_shards; ++i) {
        if (!present[i]) {
            all_data_present = false;
            break;
        }
    }
    if (all_data_present) {
        return true;
    }

    // Pick the first `data_shards` present shards (preferring data shards first).
    std::vector<size_t> selected;
    selected.reserve(data_shards);
    for (size_t i = 0; i < total && selected.size() < data_shards; ++i) {
        if (present[i]) {
            if (shards[i].size() != shard_size) {
                return false;
            }
            selected.push_back(i);
        }
    }
    if (selected.size() < data_shards) {
        return false;
    }

    // Build k x k submatrix of the encoding matrix [I_k ; Cauchy].
    std::vector<uint8_t> submatrix(data_shards * data_shards, 0);
    for (size_t r = 0; r < data_shards; ++r) {
        const size_t idx = selected[r];
        if (idx < data_shards) {
            submatrix[r * data_shards + idx] = 1;
        } else {
            const size_t p = idx - data_shards;
            for (size_t c = 0; c < data_shards; ++c) {
                submatrix[r * data_shards + c] = CauchyElem(data_shards, p, c);
            }
        }
    }

    if (!InvertMatrix(submatrix, data_shards)) {
        return false;
    }

    // Reconstruct only the missing data shards.
    for (size_t d = 0; d < data_shards; ++d) {
        if (present[d]) {
            continue;
        }
        shards[d].assign(shard_size, 0);
        for (size_t r = 0; r < data_shards; ++r) {
            const uint8_t coeff = submatrix[d * data_shards + r];
            MulAdd(shards[d].data(), shards[selected[r]].data(), coeff, shard_size);
        }
        present[d] = true;
    }

    return true;
}

} // namespace nn::fec
