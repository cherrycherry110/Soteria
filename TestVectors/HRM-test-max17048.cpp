#include <cassert>
#include <cstdint>
#include <iostream>

#include "HRM-max17048.h"

using namespace soteria::max17048;

int main()
{
    static_assert(versionSupported(0x0010), "0x0010 must be accepted");
    static_assert(versionSupported(0x0011), "0x0011 must be accepted");
    static_assert(versionSupported(0x001F), "0x001F must be accepted");
    static_assert(!versionSupported(0x0000), "zero must be rejected");
    static_assert(!versionSupported(0x0110), "wrong family must be rejected");
    static_assert(!versionSupported(0xFFFF), "floating-bus value must be rejected");

    // MAX17048 VCELL is a 16-bit big-endian register with 78.125 uV/LSB.
    assert(microvoltsFromRaw(0xC800) == 4000000UL);
    assert(microvoltsFromRaw(0xBB80) == 3750000UL);
    assert(microvoltsFromRaw(0xD980) == 4350000UL); // High valid cell voltage on 32-bit targets.
    assert(microvoltsFromRaw(0xE100) == 4500000UL); // Upper accepted boundary.
    assert(microvoltsFromRaw(0xFFFF) == 5119922UL); // Guards 32-bit overflow.

    // SOC is unsigned 8.8 fixed point. Advertising uses nearest whole percent.
    assert(percentFromRaw(0x0000) == 0);
    assert(percentFromRaw(0x5F00) == 95);
    assert(percentFromRaw(0x5F7F) == 95);
    assert(percentFromRaw(0x5F80) == 96);
    assert(percentFromRaw(0x6400) == 100);
    assert(percentFromRaw(0x6E00) == 100); // Gauge overshoot is clamped.

    // Serial diagnostics retain the gauge's 1/256% resolution rather than
    // hiding a near-full plateau behind the rounded advertising byte.
    assert(socHundredthsFromRaw(0x6000) == 9600U);
    assert(socHundredthsFromRaw(0x6040) == 9625U);
    assert(socHundredthsFromRaw(0x607F) == 9649U);
    assert(socHundredthsFromRaw(0x6080) == 9650U);
    assert(socHundredthsFromRaw(0x7800) == 12000U);

    const Sample nominal = decodeSample(0xC000, 0x4B40); // 3.84 V, 75.25%
    assert(nominal.valid);
    assert(nominal.microvolts == 3840000UL);
    assert(nominal.percent == 75);

    // Reject values that cannot describe the one-cell LiPo, rather than
    // broadcasting plausible-looking garbage after a bus/device failure.
    assert(!decodeSample(0x5000, 0x3200).valid); // 1.60 V
    assert(!decodeSample(0xF000, 0x3200).valid); // 4.80 V
    assert(!decodeSample(0xC000, 0x7900).valid); // 121% raw SOC

    std::cout << "PASS HRM MAX17048 decoding tests\n";
    return 0;
}
