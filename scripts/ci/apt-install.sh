#!/bin/bash
# Installs Ubuntu packages on a GitHub Actions runner.
#
# usage: scripts/ci/apt-install.sh <package>...
#
# The runner image comes with third-party package sources (packages.microsoft.com
# and others) that have answered 403 now and then and failed "apt-get update" for
# jobs that need nothing from them. Only Ubuntu's own sources are kept, and the
# update is retried.

set -eu

for f in /etc/apt/sources.list.d/*; do
  [ -e "$f" ] || continue
  # Ubuntu's own: a ubuntu.com mirror, the runner's mirror list or Ubuntu's archive key
  if ! grep -q -E 'ubuntu\.com|apt-mirrors\.txt|ubuntu-archive-keyring' "$f"; then
    echo "apt: skipping third-party source $(basename "$f")"
    sudo mv "$f" "/tmp/$(basename "$f").disabled"
  fi
done

for attempt in 1 2 3; do
  if sudo apt-get update; then
    break
  fi
  [ "$attempt" = 3 ] && exit 1
  echo "apt-get update failed, retrying in 15 s"
  sleep 15
done

sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
