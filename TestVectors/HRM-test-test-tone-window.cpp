#include <cstdint>
#include <cstdlib>
#include <iostream>

#include "HRM-TestToneWindow.h"

namespace {

void check(bool condition, const char *message) {
    if (!condition) {
        std::cerr << "FAIL: " << message << '\n';
        std::exit(1);
    }
}

}  // namespace

int main() {
    hrm::TestToneWindow tone;

    check(!tone.update(99u, 0u), "idle window must stay off");
    check(tone.update(100u, 1u), "a new request must start the tone");
    check(tone.update(299u, 1u), "tone must remain on before its boundary");
    check(!tone.update(300u, 1u), "tone must turn off at exactly 200 ms");
    check(!tone.update(1000u, 1u), "expired tone must not resurrect");

    check(tone.update(1001u, 2u), "a later request must start a new tone");
    check(!tone.update(1201u, 2u), "the later tone must also expire");

    hrm::TestToneWindow rollover;
    constexpr uint32_t start = 0xFFFFFFF0u;
    check(rollover.update(start, 1u), "rollover request must start");
    check(rollover.update(start + 199u, 1u), "rollover tone must stay on before boundary");
    check(!rollover.update(start + 200u, 1u), "rollover tone must expire at boundary");

    std::cout << "PASS HRM test-tone window\n";
    return 0;
}
