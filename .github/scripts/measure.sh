#!/usr/bin/env bash
# measure.sh <phase> <command...>: runs the command and adds one row to the job summary: seconds, free
# disk on / before, at its lowest while the command ran (sampled every 10 s) and after, and the lowest
# free memory. The nix store and the build directories are on /. The command's exit status is kept.
set -uo pipefail

phase=$1
shift

avail() { df -B1 --output=avail / | tail -1 | tr -d ' '; }
memavail() { awk '/^MemAvailable:/ { print $2 * 1024 }' /proc/meminfo; }
gib() { awk -v b="$1" 'BEGIN { printf "%.1f", b / 2^30 }'; }

echo "::group::df -h before $phase"
df -h
echo "::endgroup::"

samples=$(mktemp)
before=$(avail)
start=$SECONDS
(
  while :; do
    echo "$(avail) $(memavail)" >>"$samples"
    sleep 10
  done
) &
sampler=$!

"$@"
status=$?

seconds=$((SECONDS - start))
kill "$sampler" 2>/dev/null
wait "$sampler" 2>/dev/null
after=$(avail)
low_disk=$(cut -d' ' -f1 "$samples" | sort -n | head -1)
low_mem=$(cut -d' ' -f2 "$samples" | sort -n | head -1)
low_disk=$(printf '%s\n%s\n' "${low_disk:-$before}" "$after" | sort -n | head -1)
rm -f "$samples"

echo "::group::df -h after $phase"
df -h
echo "::endgroup::"
row="| $phase | $((seconds / 60)) min $((seconds % 60)) s | $(gib "$before") | $(gib "$low_disk") | $(gib "$after") | $(gib "${low_mem:-0}") | $status |"
echo "$row"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  echo "$row" >>"$GITHUB_STEP_SUMMARY"
fi
exit "$status"
