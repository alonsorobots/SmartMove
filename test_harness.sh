#!/bin/bash
#
# Smart Mover Stress Test Harness
#
# Simulates bursty disk reads while the daemon tries to move files from cache.
# Measures: reaction time (how fast daemon backs off), idle utilization
# (how fast it resumes), and whether moves impact read throughput.
#
# Usage: ./test_harness.sh [disk_name] [num_test_files]
#   disk_name:      e.g. "disk1" (default: disk1)
#   num_test_files: how many 1MB test files to create on cache (default: 50)

set -euo pipefail

DISK_NAME="${1:-disk1}"
NUM_FILES="${2:-50}"
DAEMON_SCRIPT="/mnt/user/smart_mover/source/smart.mover/usr/local/emhttp/plugins/smart.mover/smart_mover"
CONFIG_FILE="/boot/config/plugins/smart.mover/smart.mover.cfg"
LOG_FILE="/tmp/smart_mover_test.log"
RESULTS_FILE="/tmp/smart_mover_stress_results.txt"

# Resolve which share maps to this disk
SHARE_NAME=""
for cfg in /boot/config/shares/*.cfg; do
    inc=$(grep -oP 'shareInclude="\K[^"]+' "$cfg" 2>/dev/null)
    if [ "$inc" = "$DISK_NAME" ]; then
        SHARE_NAME=$(basename "$cfg" .cfg)
        break
    fi
done

if [ -z "$SHARE_NAME" ]; then
    echo "ERROR: No share found that maps to $DISK_NAME"
    exit 1
fi

# Resolve block device for this disk
DEVICE=$(awk -v target="$DISK_NAME" '
    /^\["[^"]+"\]/ { gsub(/[\[\]"]/, ""); current = $0 }
    /^device=/ { if (current == target) { gsub(/device=|"/, ""); print $0; exit } }
' /var/local/emhttp/disks.ini 2>/dev/null)

if [ -z "$DEVICE" ]; then
    echo "ERROR: Could not find block device for $DISK_NAME"
    exit 1
fi

echo "============================================"
echo " Smart Mover Stress Test"
echo "============================================"
echo " Target disk:    $DISK_NAME ($DEVICE)"
echo " Share:          $SHARE_NAME"
echo " Test files:     $NUM_FILES x 1MB"
echo " Cache path:     /mnt/cache/$SHARE_NAME/stress_test/"
echo " Dest path:      /mnt/$DISK_NAME/$SHARE_NAME/stress_test/"
echo "============================================"
echo ""

# -----------------------------------------------------------------------
# Setup
# -----------------------------------------------------------------------

cleanup() {
    echo ""
    echo "Cleaning up..."
    # Stop daemon if running
    if [ -f /var/run/smart_mover.pid ]; then
        kill "$(cat /var/run/smart_mover.pid)" 2>/dev/null
        sleep 2
    fi
    # Kill any dd stress processes we started
    if [ -n "${DD_PIDS:-}" ]; then
        for p in $DD_PIDS; do
            kill "$p" 2>/dev/null
        done
    fi
    rm -rf "/mnt/cache/$SHARE_NAME/stress_test" "/mnt/$DISK_NAME/$SHARE_NAME/stress_test"
    rm -f /var/run/smart_mover.pid /var/run/smart_mover.lock
    echo "Done."
}
trap cleanup EXIT

# Create test files on cache
echo "Creating $NUM_FILES test files on cache..."
mkdir -p "/mnt/cache/$SHARE_NAME/stress_test"
for i in $(seq 1 "$NUM_FILES"); do
    dd if=/dev/urandom of="/mnt/cache/$SHARE_NAME/stress_test/file_$(printf '%03d' $i).bin" \
        bs=1M count=1 2>/dev/null
done
echo "Done. Total: $(du -sh "/mnt/cache/$SHARE_NAME/stress_test" | cut -f1)"

# Configure daemon for stress test: low threshold, short interval
cat > "$CONFIG_FILE" << EOF
enabled="yes"
cacheThreshold="1"
emergencyThreshold="99"
ioThreshold="5000"
checkInterval="5"
testMode="no"
skipParity="no"
notify="no"
logFile="$LOG_FILE"
logMaxLines="50000"
EOF

# -----------------------------------------------------------------------
# Test 1: Baseline -- Move files with disk idle
# -----------------------------------------------------------------------

echo ""
echo "=== TEST 1: Baseline (disk idle) ==========================="
echo "Moving files with no competing I/O..."

rm -f "$LOG_FILE" /var/run/smart_mover.pid /var/run/smart_mover.lock

T1_START=$(date +%s%N)
"$DAEMON_SCRIPT" start &
DAEMON_PID=$!

# Wait for all files to be moved or 120s timeout
TIMEOUT=120
WAITED=0
while [ $WAITED -lt $TIMEOUT ]; do
    remaining=$(find "/mnt/cache/$SHARE_NAME/stress_test" -type f 2>/dev/null | wc -l)
    if [ "$remaining" -eq 0 ]; then
        break
    fi
    sleep 1
    WAITED=$((WAITED + 1))
done

T1_END=$(date +%s%N)
T1_MS=$(( (T1_END - T1_START) / 1000000 ))

kill "$DAEMON_PID" 2>/dev/null
wait "$DAEMON_PID" 2>/dev/null

T1_MOVED=$(grep -c "^.* Moved:" "$LOG_FILE" 2>/dev/null || echo 0)
T1_FAILED=$(grep -c "^.* FAILED:" "$LOG_FILE" 2>/dev/null || echo 0)

echo "  Files moved:  $T1_MOVED"
echo "  Files failed: $T1_FAILED"
echo "  Time:         ${T1_MS}ms"
echo "  Throughput:   $(echo "scale=1; $T1_MOVED * 1024 / ($T1_MS / 1000)" | bc 2>/dev/null || echo "N/A") kB/s"

# -----------------------------------------------------------------------
# Re-create test files for next test
# -----------------------------------------------------------------------

echo ""
echo "Re-creating test files..."
rm -rf "/mnt/$DISK_NAME/$SHARE_NAME/stress_test"
mkdir -p "/mnt/cache/$SHARE_NAME/stress_test"
for i in $(seq 1 "$NUM_FILES"); do
    dd if=/dev/urandom of="/mnt/cache/$SHARE_NAME/stress_test/file_$(printf '%03d' $i).bin" \
        bs=1M count=1 2>/dev/null
done

# -----------------------------------------------------------------------
# Test 2: Bursty I/O -- 10s burst, 5s pause, repeat
# -----------------------------------------------------------------------

echo ""
echo "=== TEST 2: Bursty I/O (10s burst / 5s pause) =============="
echo "Simulating GPU-like read pattern..."

rm -f "$LOG_FILE" /var/run/smart_mover.pid /var/run/smart_mover.lock

T2_START=$(date +%s%N)
"$DAEMON_SCRIPT" start &
DAEMON_PID=$!

# Run bursty dd in background
DD_PIDS=""
(
    for cycle in 1 2 3 4; do
        # BURST: hammer the disk for 10 seconds
        dd if="/dev/$DEVICE" of=/dev/null bs=1M count=300 iflag=direct 2>/dev/null &
        local_pid=$!
        sleep 10
        kill $local_pid 2>/dev/null
        wait $local_pid 2>/dev/null

        # PAUSE: let disk go idle for 5 seconds
        sleep 5
    done
) &
BURST_PID=$!
DD_PIDS="$BURST_PID"

# Wait for all files to be moved or 120s timeout
TIMEOUT=120
WAITED=0
while [ $WAITED -lt $TIMEOUT ]; do
    remaining=$(find "/mnt/cache/$SHARE_NAME/stress_test" -type f 2>/dev/null | wc -l)
    if [ "$remaining" -eq 0 ]; then
        break
    fi
    # Also check if burst script finished
    if ! kill -0 "$BURST_PID" 2>/dev/null && [ "$remaining" -gt 0 ]; then
        # Burst done but files remain -- give daemon time to catch up
        :
    fi
    sleep 1
    WAITED=$((WAITED + 1))
done

T2_END=$(date +%s%N)
T2_MS=$(( (T2_END - T2_START) / 1000000 ))

kill "$DAEMON_PID" 2>/dev/null
kill "$BURST_PID" 2>/dev/null
wait "$DAEMON_PID" 2>/dev/null
wait "$BURST_PID" 2>/dev/null
DD_PIDS=""

T2_MOVED=$(grep -c "^.* Moved:" "$LOG_FILE" 2>/dev/null || echo 0)
T2_FAILED=$(grep -c "^.* FAILED:" "$LOG_FILE" 2>/dev/null || echo 0)
T2_SKIPPED=$(grep -c "busy" "$LOG_FILE" 2>/dev/null || echo 0)

echo "  Files moved:  $T2_MOVED"
echo "  Files failed: $T2_FAILED"
echo "  Disk-busy skips: $T2_SKIPPED"
echo "  Time:         ${T2_MS}ms"

# -----------------------------------------------------------------------
# Re-create test files for next test
# -----------------------------------------------------------------------

echo ""
echo "Re-creating test files..."
rm -rf "/mnt/$DISK_NAME/$SHARE_NAME/stress_test"
mkdir -p "/mnt/cache/$SHARE_NAME/stress_test"
for i in $(seq 1 "$NUM_FILES"); do
    dd if=/dev/urandom of="/mnt/cache/$SHARE_NAME/stress_test/file_$(printf '%03d' $i).bin" \
        bs=1M count=1 2>/dev/null
done

# -----------------------------------------------------------------------
# Test 3: Rapid bursts -- 3s burst, 2s pause
# -----------------------------------------------------------------------

echo ""
echo "=== TEST 3: Rapid bursts (3s burst / 2s pause) ============="
echo "Simulating rapid, choppy workload..."

rm -f "$LOG_FILE" /var/run/smart_mover.pid /var/run/smart_mover.lock

T3_START=$(date +%s%N)
"$DAEMON_SCRIPT" start &
DAEMON_PID=$!

(
    for cycle in $(seq 1 8); do
        dd if="/dev/$DEVICE" of=/dev/null bs=1M count=100 iflag=direct 2>/dev/null &
        local_pid=$!
        sleep 3
        kill $local_pid 2>/dev/null
        wait $local_pid 2>/dev/null
        sleep 2
    done
) &
BURST_PID=$!
DD_PIDS="$BURST_PID"

TIMEOUT=120
WAITED=0
while [ $WAITED -lt $TIMEOUT ]; do
    remaining=$(find "/mnt/cache/$SHARE_NAME/stress_test" -type f 2>/dev/null | wc -l)
    if [ "$remaining" -eq 0 ]; then
        break
    fi
    sleep 1
    WAITED=$((WAITED + 1))
done

T3_END=$(date +%s%N)
T3_MS=$(( (T3_END - T3_START) / 1000000 ))

kill "$DAEMON_PID" 2>/dev/null
kill "$BURST_PID" 2>/dev/null
wait "$DAEMON_PID" 2>/dev/null
wait "$BURST_PID" 2>/dev/null
DD_PIDS=""

T3_MOVED=$(grep -c "^.* Moved:" "$LOG_FILE" 2>/dev/null || echo 0)
T3_SKIPPED=$(grep -c "busy" "$LOG_FILE" 2>/dev/null || echo 0)

echo "  Files moved:  $T3_MOVED"
echo "  Disk-busy skips: $T3_SKIPPED"
echo "  Time:         ${T3_MS}ms"

# -----------------------------------------------------------------------
# Results Summary
# -----------------------------------------------------------------------

echo ""
echo "============================================"
echo " RESULTS SUMMARY"
echo "============================================"
echo ""
echo " Test 1 (idle):          ${T1_MS}ms for $T1_MOVED files"
echo " Test 2 (10s/5s burst):  ${T2_MS}ms for $T2_MOVED files, $T2_SKIPPED skips"
echo " Test 3 (3s/2s burst):   ${T3_MS}ms for $T3_MOVED files, $T3_SKIPPED skips"
echo ""
echo " Key questions:"
echo "   - Did Test 1 throughput match raw disk speed?"
echo "   - Did Test 2/3 successfully move files only during pauses?"
echo "   - How many cycles were wasted on busy-skips?"
echo ""
echo " Full logs: $LOG_FILE"
echo "============================================"

# Save summary
cat > "$RESULTS_FILE" << EOFR
Smart Mover Stress Test Results
Date: $(date)
Disk: $DISK_NAME ($DEVICE)
Share: $SHARE_NAME
Files per test: $NUM_FILES x 1MB

Test 1 (idle):          ${T1_MS}ms, ${T1_MOVED} moved, ${T1_FAILED} failed
Test 2 (10s/5s burst):  ${T2_MS}ms, ${T2_MOVED} moved, ${T2_SKIPPED} busy-skips
Test 3 (3s/2s burst):   ${T3_MS}ms, ${T3_MOVED} moved, ${T3_SKIPPED} busy-skips
EOFR

echo "Results saved to: $RESULTS_FILE"
