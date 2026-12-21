#!/usr/bin/env bash
# Runs the native audio tests one file at a time, each with its own limit.
#
# A single `flutter test` over all files lets one stuck file hang the whole
# job until the job timeout, with no clue which file or where it is stuck:
# package:test puts no deadline on teardown, so a native load stuck holding
# the player's lock can make release()/dispose() in cleanup wait forever.
# Here a file that passes its limit is reported, the native thread stacks
# are dumped with gdb, the file's process group is killed, and the
# remaining files still run.
#
# NATIVE_FILE_LIMIT overrides the per-file limit in seconds (default 180).
# Extra arguments replace the default file list (used by local probes).
set -u

limit="${NATIVE_FILE_LIMIT:-180}"

files=(
  test/desktop/audio_levels_native_test.dart
  test/desktop/audio_native_test.dart
  test/desktop/media_handler_native_test.dart
  test/desktop/playback_buffer_native_test.dart
  test/desktop/queue_failed_track_native_test.dart
  test/desktop/queue_restore_native_test.dart
  test/desktop/radio_stations_native_test.dart
  test/desktop/wave_playback_continuity_test.dart
)
if [ "$#" -gt 0 ]; then
  files=("$@")
fi

# True while $1 exists and is not a zombie waiting to be reaped.
running() {
  local state
  state="$(ps -o stat= -p "$1" 2>/dev/null)" || return 1
  [ -n "$state" ] && [ "${state#Z}" = "$state" ]
}

failures=0
for file in "${files[@]}"; do
  echo "::group::$file (limit ${limit}s)"
  # Own session/process group, so a stuck file can be killed together with
  # the flutter_tester it spawned instead of orphaning it on the audio sink.
  setsid flutter test --concurrency=1 "$file" &
  pid=$!
  started="$(date +%s)"
  timed_out=0
  while running "$pid"; do
    if [ "$(( $(date +%s) - started ))" -ge "$limit" ]; then
      timed_out=1
      break
    fi
    sleep 1
  done

  if [ "$timed_out" -eq 1 ]; then
    echo "::error file=$file::Native test file did not finish within ${limit}s; dumping native thread stacks, killing it and continuing with the next file"
    # Best effort: no stacks is still better than no next file.
    for tester in $(pgrep -g "$pid" -x flutter_tester 2>/dev/null || true); do
      echo "--- thread stacks of flutter_tester (pid $tester) ---"
      timeout 30 sudo gdb -batch -p "$tester" \
        -ex "set pagination off" \
        -ex "thread apply all bt" \
        || echo "gdb failed for pid $tester; continuing without stacks"
    done
    kill -TERM -- "-$pid" 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      running "$pid" || break
      sleep 1
    done
    kill -KILL -- "-$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null
    status=124
  else
    wait "$pid"
    status=$?
  fi
  echo "::endgroup::"

  if [ "$status" -ne 0 ]; then
    echo "FAILED ($status): $file"
    failures=$((failures + 1))
  else
    echo "Passed: $file"
  fi
done

if [ "$failures" -ne 0 ]; then
  echo "$failures of ${#files[@]} native test files failed"
  exit 1
fi
echo "All ${#files[@]} native test files passed"
