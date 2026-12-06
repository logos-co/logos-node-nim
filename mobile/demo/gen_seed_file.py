#!/usr/bin/env python3
"""Generate a deterministic xorshift32 binary file matching demo_storage.nim's verifier.

Usage: gen_seed_file.py OUT_PATH SIZE_BYTES SEED_HEX
"""

import sys


def main() -> int:
    if len(sys.argv) != 4:
        sys.stderr.write("usage: gen_seed_file.py OUT_PATH SIZE_BYTES SEED_HEX\n")
        return 2
    out_path = sys.argv[1]
    size = int(sys.argv[2])
    x = int(sys.argv[3], 16) & 0xFFFFFFFF

    chunk_size = 256 * 1024
    with open(out_path, "wb") as f:
        remaining = size
        while remaining > 0:
            n = min(chunk_size, remaining)
            buf = bytearray(n)
            for i in range(n):
                x = (x ^ ((x << 13) & 0xFFFFFFFF)) & 0xFFFFFFFF
                x = (x ^ (x >> 17)) & 0xFFFFFFFF
                x = (x ^ ((x << 5) & 0xFFFFFFFF)) & 0xFFFFFFFF
                buf[i] = x & 0xFF
            f.write(buf)
            remaining -= n
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
