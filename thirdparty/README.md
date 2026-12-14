# Third-party sources

Compiled directly into `libn2n` (no system libraries needed) for the edge's
router port mapping (`src/n2n_port_mapping.c`). Only the client library
sources are kept; samples, tests and build files are left out.

| Directory    | Project                                      | Version                                      | License      |
| ------------ | -------------------------------------------- | -------------------------------------------- | ------------ |
| `miniupnpc/` | [miniupnp](https://github.com/miniupnp/miniupnp) (`miniupnpc/`) | tag `miniupnpc_2_3_5`                        | BSD-3-Clause |
| `libnatpmp/` | [libnatpmp](https://github.com/miniupnp/libnatpmp) | commit `134fc89e2781` (2025-04-03; its `VERSION` file was not updated upstream) | BSD-3-Clause |

`miniupnpc/src/miniupnpcstrings.h` is written by hand; upstream generates it
at build time.
