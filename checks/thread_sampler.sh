#!/bin/sh
# Investigation only (stall harness): once per kyavserver process, four seconds after it started, write
# what each of its threads is doing (state, CPU ticks, the system call it is in) to /tmp/samples/<pid>/threads.
# A video encoder that never sends its first packet is still alive at that age; this shows where it waits.
mkdir -p /tmp/samples
while true; do
  for p in $(ps -eo pid,comm | awk '$2 ~ /kyavserver|pulse/ {print $1}'); do
    age=$(ps -o etimes= -p "$p" | tr -d ' ')
    if [ "${age:-0}" -ge 4 ] && [ ! -e "/tmp/samples/$p" ]; then
      mkdir -p "/tmp/samples/$p"
      for t in "/proc/$p"/task/*; do
        echo "tid=$(basename "$t") comm=$(cat "$t/comm") state/utime/stime=$(awk '{print $3,$14,$15}' "$t/stat") syscall=$(cut -d' ' -f1-3 "$t/syscall" 2>&1) wchan=$(cat "$t/wchan")"
      done > "/tmp/samples/$p/threads" 2>&1
    fi
  done
  sleep 1
done
