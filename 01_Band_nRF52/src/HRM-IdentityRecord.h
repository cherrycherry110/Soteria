#pragma once

#include <stdint.h>
#include <string.h>

namespace hrm {

// Identity wire format: pipe-delimited UTF-8 ('|' is ASCII, so it never occurs
// inside a multi-byte sequence). Fields, 1-based:
//
//   1 "<First> <Last>" | 2 age | 3 gender | 4 YYYY-MM-DD | 5 SSN |
//   6 RESERVED, always empty -- the blood type until decision D3 (2026-09-25) |
//   7 predispositions | 8 emergency contact
//
// Field 6 stays as an empty placeholder so fields 7-8 keep their positions for
// every parser already deployed (older app builds read an empty field 6 as
// "blood type not recorded"). Fields 5-8 are optional and trailing empty ones
// are omitted, exactly as the Inject writer encodes them.
//
// identityDropField6() empties a non-empty field 6 in place and then drops
// trailing empty optional fields (never the four mandatory ones). Returns the
// new length, which is never longer than len. Idempotent.
inline uint16_t identityDropField6(uint8_t* buf, uint16_t len)
{
    uint16_t pipes = 0;
    uint16_t start = 0;
    uint16_t end = len;
    for (uint16_t i = 0; i < len; ++i) {
        if (buf[i] != '|') continue;
        ++pipes;
        if (pipes == 5) {
            start = static_cast<uint16_t>(i + 1);
        } else if (pipes == 6) {
            end = i;
            break;
        }
    }
    if (pipes < 5) return len;   // no 6th field at all

    if (end > start) {
        memmove(buf + start, buf + end, len - end);
        len = static_cast<uint16_t>(len - (end - start));
    }

    uint16_t total = 0;
    for (uint16_t i = 0; i < len; ++i) {
        if (buf[i] == '|') ++total;
    }
    // A trailing '|' means an empty last field; with >= 4 pipes that field
    // is optional (5th or later), so it goes.
    while (len > 0 && buf[len - 1] == '|' && total >= 4) {
        --len;
        --total;
    }
    return len;
}

}  // namespace hrm
