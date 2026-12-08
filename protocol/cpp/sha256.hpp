// sha256.hpp - SHA-256 one-shot hashing for host-side protocol code.
//
// The block compression function below is Jeffrey Walton's public-domain
// reference implementation (noloader/SHA-Intrinsics, sha256.c), unchanged.
// The streaming wrapper (init/update/final padding) is a thin standard
// wrapper around it. This file is host-test infrastructure only; firmware
// continues to use mbedTLS and is not affected by this code.
#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <string>
#include <string_view>
#include <vector>

namespace coopproto {
namespace detail {

inline uint32_t rotr(uint32_t x, uint32_t n) {
    return (x >> n) | (x << (32 - n));
}

// Public-domain SHA-256 block function (Jeffrey Walton / noloader).
inline void sha256Process(uint32_t state[8], const uint8_t* data, uint32_t length) {
    static const uint32_t K256[64] = {
        0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5,
        0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5,
        0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3,
        0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174,
        0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC,
        0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
        0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7,
        0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967,
        0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13,
        0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85,
        0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3,
        0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
        0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5,
        0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3,
        0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208,
        0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2
    };
#define COOP_SIG0(x) (rotr((x), 2) ^ rotr((x), 13) ^ rotr((x), 22))
#define COOP_SIG1(x) (rotr((x), 6) ^ rotr((x), 11) ^ rotr((x), 25))
#define COOP_sig0(x) (rotr((x), 7) ^ rotr((x), 18) ^ ((x) >> 3))
#define COOP_sig1(x) (rotr((x), 17) ^ rotr((x), 19) ^ ((x) >> 10))
#define COOP_CH(x, y, z) (((x) & (y)) ^ (~(x) & (z)))
#define COOP_MAJ(x, y, z) (((x) & (y)) ^ ((x) & (z)) ^ ((y) & (z)))

    uint32_t a, b, c, d, e, f, g, h, s0, s1, T1, T2;
    uint32_t X[16];

    while (length >= 64) {
        a = state[0]; b = state[1]; c = state[2]; d = state[3];
        e = state[4]; f = state[5]; g = state[6]; h = state[7];

        for (uint32_t i = 0; i < 16; i++) {
            X[i] = (uint32_t(data[0]) << 24) | (uint32_t(data[1]) << 16) |
                   (uint32_t(data[2]) << 8) | uint32_t(data[3]);
            data += 4;

            T1 = h + COOP_SIG1(e) + COOP_CH(e, f, g) + K256[i] + X[i];
            T2 = COOP_SIG0(a) + COOP_MAJ(a, b, c);
            h = g; g = f; f = e; e = d + T1;
            d = c; c = b; b = a; a = T1 + T2;
        }

        for (uint32_t i = 16; i < 64; i++) {
            s0 = COOP_sig0(X[(i + 1) & 0x0f]);
            s1 = COOP_sig1(X[(i + 14) & 0x0f]);
            X[i & 0xf] += s0 + s1 + X[(i + 9) & 0x0f];

            T1 = h + COOP_SIG1(e) + COOP_CH(e, f, g) + K256[i] + X[i & 0xf];
            T2 = COOP_SIG0(a) + COOP_MAJ(a, b, c);
            h = g; g = f; f = e; e = d + T1;
            d = c; c = b; b = a; a = T1 + T2;
        }

        state[0] += a; state[1] += b; state[2] += c; state[3] += d;
        state[4] += e; state[5] += f; state[6] += g; state[7] += h;

        length -= 64;
    }

#undef COOP_SIG0
#undef COOP_SIG1
#undef COOP_sig0
#undef COOP_sig1
#undef COOP_CH
#undef COOP_MAJ
}

inline std::array<uint8_t, 32> sha256(std::string_view data) {
    uint32_t state[8] = {
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
    };

    const size_t len = data.size();
    const size_t rem = len % 64;
    const size_t padLen = (rem < 56) ? (56 - rem) : (120 - rem);
    std::vector<uint8_t> buf(data.begin(), data.end());
    buf.push_back(0x80);
    buf.resize(len + padLen, 0x00);
    const uint64_t bitLen = uint64_t(len) * 8;
    for (int i = 0; i < 8; i++) {
        buf.push_back(uint8_t(bitLen >> (56 - i * 8)));
    }

    sha256Process(state, buf.data(), uint32_t(buf.size()));

    std::array<uint8_t, 32> out{};
    for (int i = 0; i < 8; i++) {
        out[i * 4 + 0] = uint8_t(state[i] >> 24);
        out[i * 4 + 1] = uint8_t(state[i] >> 16);
        out[i * 4 + 2] = uint8_t(state[i] >> 8);
        out[i * 4 + 3] = uint8_t(state[i]);
    }
    return out;
}

}  // namespace detail

inline std::array<uint8_t, 32> sha256(std::string_view data) {
    return detail::sha256(data);
}

inline std::string sha256Hex(std::string_view data) {
    static const char* kHex = "0123456789abcdef";
    const auto digest = sha256(data);
    std::string out(64, '0');
    for (int i = 0; i < 32; i++) {
        out[i * 2] = kHex[digest[i] >> 4];
        out[i * 2 + 1] = kHex[digest[i] & 0x0f];
    }
    return out;
}

}  // namespace coopproto
