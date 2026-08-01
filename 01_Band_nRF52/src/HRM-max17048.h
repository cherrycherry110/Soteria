#pragma once

#include <stdint.h>

namespace soteria {
namespace max17048 {

// MAX17048 VCELL uses the full big-endian 16-bit register value at
// 78.125 microvolts per least-significant bit. SOC is unsigned 8.8 fixed point.
constexpr uint8_t kAddress = 0x36;
constexpr uint8_t kVcellRegister = 0x02;
constexpr uint8_t kSocRegister = 0x04;
constexpr uint8_t kVersionRegister = 0x08;

constexpr uint32_t kMinimumCellMicrovolts = 2500000UL;
constexpr uint32_t kMaximumCellMicrovolts = 4500000UL;
constexpr uint16_t kMaximumRawSoc = 120U * 256U;

struct Sample {
    uint16_t rawVcell;
    uint16_t rawSoc;
    uint32_t microvolts;
    uint8_t percent;
    bool valid;
};

// Maxim identifies MAX17048/MAX17049 silicon with VERSION 0x001x.
constexpr bool versionSupported(uint16_t version)
{
    return (version & 0xFFF0U) == 0x0010U;
}

constexpr uint32_t microvoltsFromRaw(uint16_t raw)
{
    return static_cast<uint32_t>(
        (static_cast<uint64_t>(raw) * 78125ULL + 500ULL) / 1000ULL);
}

static_assert(microvoltsFromRaw(0xD980U) == 4350000UL,
              "MAX17048 high-voltage conversion must be target-width safe");
static_assert(microvoltsFromRaw(0xE100U) == 4500000UL,
              "MAX17048 upper accepted voltage must not overflow");

constexpr uint8_t percentFromRaw(uint16_t raw)
{
    return (((static_cast<uint32_t>(raw) + 128UL) >> 8U) > 100UL)
               ? 100U
               : static_cast<uint8_t>((static_cast<uint32_t>(raw) + 128UL) >> 8U);
}

// Preserve two decimal places for query-only diagnostics. Truncation reflects
// only information present in the gauge's unsigned 8.8 SOC register; the exact
// register value is printed alongside it for lossless bench capture.
constexpr uint16_t socHundredthsFromRaw(uint16_t raw)
{
    return static_cast<uint16_t>(
        (static_cast<uint32_t>(raw) * 100UL) / 256UL);
}

inline Sample decodeSample(uint16_t rawVcell, uint16_t rawSoc)
{
    const uint32_t microvolts = microvoltsFromRaw(rawVcell);
    const bool valid = microvolts >= kMinimumCellMicrovolts &&
                       microvolts <= kMaximumCellMicrovolts &&
                       rawSoc <= kMaximumRawSoc;
    return Sample{rawVcell, rawSoc, microvolts, percentFromRaw(rawSoc), valid};
}

} // namespace max17048
} // namespace soteria
