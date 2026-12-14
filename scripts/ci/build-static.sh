#!/bin/bash
#
# Build fully static Linux x86_64 binaries (edge, supernode, n2n-keygen) with musl.
#
# usage: build-static.sh <generic|aesni>
#
#   generic  runs on any x86_64 CPU
#   aesni    built with -march=x86-64-v2 -maes (Intel AES-NI for the AES cipher,
#            SSSE3/SSE4 for the others); needs a CPU from about 2010 or later.
#            edge and supernode check the CPU at start and refuse to run without it.
#
# Static musl binaries need no glibc of any version, so they run on old and new
# distributions alike (CentOS 7, Debian 9, Alpine, ...). Name lookups (supernode
# host names) use musl's own resolver from /etc/resolv.conf and /etc/hosts.
#
# Needs musl-tools (musl-gcc) and the Linux kernel headers (linux-libc-dev); both
# are on Ubuntu. Run from the top of the source tree; it runs autogen and configure.

set -euo pipefail

variant="${1:-generic}"
case "$variant" in
  generic) march_flags="" ;;
  aesni)   march_flags="-march=x86-64-v2 -maes" ;;
  *) echo "usage: $0 <generic|aesni>" >&2; exit 2 ;;
esac

command -v musl-gcc >/dev/null || { echo "musl-gcc not found (apt-get install musl-tools)" >&2; exit 1; }

# musl-gcc leaves out /usr/include so glibc's headers don't leak in; give it only the
# kernel's (linux/, asm/, asm-generic/), which the TUN code needs
kinc="$(pwd)/.musl-kernel-include"
rm -rf "$kinc"
mkdir -p "$kinc"
ln -s /usr/include/linux "$kinc/linux"
ln -s /usr/include/asm-generic "$kinc/asm-generic"
ln -s "/usr/include/$(gcc -print-multiarch)/asm" "$kinc/asm"

./autogen.sh >/dev/null
N2N_OSNAME="Linux x86_64 static ($variant)" \
  CC=musl-gcc CFLAGS="$march_flags -idirafter $kinc" LDFLAGS="-static" ./configure
make clean >/dev/null
make -j"$(nproc)"

for b in edge supernode tools/n2n-keygen; do
  if ! file "$b" | grep -q 'statically linked'; then
    echo "$b is not statically linked:" >&2
    file "$b" >&2
    exit 1
  fi
done
file edge supernode tools/n2n-keygen
