/**
 * (C) 2007-21 - ntop.org and contributors
 *
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not see see <http://www.gnu.org/licenses/>
 *
 */


// taken from https://github.com/Logan007/pearsonB
// this is free and unencumbered software released into the public domain


#include <string.h>    // memcpy()
#include "pearson.h"


/* input and output need not be aligned: memcpy() is a plain load/store where the cpu allows it */
static inline uint64_t pearson_ld64 (const void *p) { uint64_t v; memcpy(&v, p, sizeof(v)); return v; }
static inline void pearson_st64 (uint8_t *p, int i, uint64_t v) { memcpy(p + 8 * i, &v, sizeof(v)); }


// Christopher Wellons' triple32 from https://github.com/skeeto/hash-prospector
// published under The Unlicense
#define permute32(in) \
    in ^= in >> 17;   \
    in *= 0xed5ad4bb; \
    in ^= in >> 11;   \
    in *= 0xac4c1b51; \
    in ^= in >> 15;   \
    in *= 0x31848bab; \
    in ^= in >> 14

// David Stafford's Mix13 from http://zimbry.blogspot.com/2011/09/better-bit-mixing-improving-on.html
// the author clarified via eMail that this of his work is released to the public domain
#define permute64(in)         \
    in ^= (in >> 30);         \
    in *= 0xbf58476d1ce4e5b9; \
    in ^= (in >> 27);         \
    in *= 0x94d049bb133111eb; \
    in ^= (in >> 31)

#define dec1(in) \
    in--

#define dec2(in) \
    dec1(in);    \
    dec1(in)

#define dec3(in) \
    dec2(in);    \
    dec1(in)

#define dec4(in) \
    dec3(in);    \
    dec1(in)

#define hash_round(hash, in, part) \
    hash##part ^= in;              \
    dec##part(hash##part);         \
    permute64(hash##part)


void pearson_hash_256 (uint8_t *out, const uint8_t *in, size_t len) {

    const uint8_t *current;
    current = in;
    uint64_t org_len = len;
    uint64_t hash1 = 0;
    uint64_t hash2 = 0;
    uint64_t hash3 = 0;
    uint64_t hash4 = 0;

    while (len > 7) {
        // digest words little endian first
        hash_round(hash, le64toh(pearson_ld64(current)), 1);
        hash_round(hash, le64toh(pearson_ld64(current)), 2);
        hash_round(hash, le64toh(pearson_ld64(current)), 3);
        hash_round(hash, le64toh(pearson_ld64(current)), 4);

        current += 8;
        len-=8;
    }

    // handle the rest
    hash1 = ~hash1;
    hash2 = ~hash2;
    hash3 = ~hash3;
    hash4 = ~hash4;

    while(len) {
        // byte-wise, no endianess
        hash_round(hash, *current, 1);
        hash_round(hash, *current, 2);
        hash_round(hash, *current, 3);
        hash_round(hash, *current, 4);

        current++;
        len--;
    }

    // digest length
    hash1 = ~hash1;
    hash2 = ~hash2;
    hash3 = ~hash3;
    hash4 = ~hash4;

    hash_round(hash, org_len, 1);
    hash_round(hash, org_len, 2);
    hash_round(hash, org_len, 3);
    hash_round(hash, org_len, 4);

    // hash string is stored big endian, the natural way to read
    pearson_st64(out, 0, htobe64(hash4));
    pearson_st64(out, 1, htobe64(hash3));
    pearson_st64(out, 2, htobe64(hash2));
    pearson_st64(out, 3, htobe64(hash1));
}


void pearson_hash_128 (uint8_t *out, const uint8_t *in, size_t len) {

    const uint8_t *current;
    current = in;
    uint64_t org_len = len;
    uint64_t hash1 = 0;
    uint64_t hash2 = 0;

    while (len > 7) {
        // digest words little endian first
        hash_round(hash, le64toh(pearson_ld64(current)), 1);
        hash_round(hash, le64toh(pearson_ld64(current)), 2);

        current += 8;
        len-=8;
    }

    // handle the rest
    hash1 = ~hash1;
    hash2 = ~hash2;

    while(len) {
        // byte-wise, no endianess
        hash_round(hash, *current, 1);
        hash_round(hash, *current, 2);

        current++;
        len--;
    }

    // digest length
    hash1 = ~hash1;
    hash2 = ~hash2;

    hash_round(hash, org_len, 1);
    hash_round(hash, org_len, 2);

    // hash string is stored big endian, the natural way to read
    pearson_st64(out, 0, htobe64(hash2));
    pearson_st64(out, 1, htobe64(hash1));
}


uint64_t pearson_hash_64 (const uint8_t *in, size_t len) {

    const uint8_t *current;
    current = in;
    uint64_t org_len = len;
    uint64_t hash1 = 0;

    while(len > 7) {
        // digest words little endian first
        hash_round(hash, le64toh(pearson_ld64(current)), 1);

        current += 8;
        len-=8;
    }

    // handle the rest
    hash1 = ~hash1;
    while(len) {
        // byte-wise, no endianess
        hash_round(hash, *current, 1);

        current++;
        len--;
    }

    // digest length
    hash1 = ~hash1;
    hash_round(hash, org_len, 1);

    // caller is responsible for storing it big endian to memory (if ever)
    return hash1;
}


uint32_t pearson_hash_32 (const uint8_t *in, size_t len) {

    return pearson_hash_64(in, len);
}


uint16_t pearson_hash_16 (const uint8_t *in, size_t len) {

    return pearson_hash_64(in, len);
}


void pearson_hash_init(void) {

}
