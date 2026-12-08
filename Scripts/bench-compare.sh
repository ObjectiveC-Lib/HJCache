#!/bin/zsh
#
# bench-compare.sh — before/after performance comparison of HJCache.
#
# Runs the same benchmarks (Example-Swift/HJCacheDemoBenchmarks, scheme HJCacheBenchmarks, Release)
# against a git ref ("before") and the current working tree ("after"), alternating rounds,
# and prints a table of medians with the ratio before/after.
#
# Usage:
#   Scripts/bench-compare.sh [base-ref] [rounds]
#     base-ref  git ref to compare against (default: HEAD, i.e. your uncommitted changes vs the last commit).
#               It must contain Package.swift (2.1.0 or later). Typical: commit your optimization on a branch
#               and compare against its parent, e.g. `Scripts/bench-compare.sh master`.
#     rounds    number of alternating rounds (default: 3)
#   Environment:
#     HJ_BENCH_DEVICE  simulator name (default: "iPhone 17 Pro")
#     HJ_BENCH_DEST    full xcodebuild destination instead, e.g. "id=<UDID of a connected iPhone>" (a physical device)
#     HJ_BENCH_TEAM    development team for signing on a device (DEVELOPMENT_TEAM, automatic signing)
#     HJ_BENCH_ONLY    run only these tests, e.g. "testB05_ReadLatencyDuring64MBWrite testB09_Remove1000WhileReading"
#                      (other classes: "HJSDBridgeBenchmarkTests" or "HJSDBridgeBenchmarkTests/testS01_...")
#     HJ_BENCH_KEEP=1  keep the temp directory (logs) afterwards
#
# Both sides use the benchmark target and the Example-Swift project of the working tree; only the
# library sources (HJCache/) differ. Numbers from the simulator are not device numbers: compare ratios.
#
set -e
set -o pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
BASE_REF=${1:-HEAD}
ROUNDS=${2:-3}
DEVICE=${HJ_BENCH_DEVICE:-"iPhone 17 Pro"}
DEST=${HJ_BENCH_DEST:-"platform=iOS Simulator,name=$DEVICE"}
SIGN_ARGS=()
if [[ -n "$HJ_BENCH_TEAM" ]]; then SIGN_ARGS=(-allowProvisioningUpdates DEVELOPMENT_TEAM="$HJ_BENCH_TEAM"); fi

cd "$REPO"
BASE_SHA=$(git rev-parse --short "$BASE_REF")
# Spotlight skips folders named *.noindex: indexing the two source copies and builds loaded the machine during runs
WORK_PARENT=$(mktemp -d "${TMPDIR:-/tmp}/hjcache-bench.XXXXXX")
WORK="$WORK_PARENT/work.noindex"
mkdir "$WORK"
[[ -n "$HJ_BENCH_KEEP" ]] || trap 'rm -rf "$WORK_PARENT"' EXIT
echo "before: $BASE_REF ($BASE_SHA)   after: working tree   rounds: $ROUNDS   destination: $DEST"
echo "work dir: $WORK"

# The Example-Swift project refers to the package as ../../HJCache, so each copy lives in <side>/HJCache.
mkdir -p "$WORK/before/HJCache" "$WORK/after/HJCache"
git archive "$BASE_REF" | tar -x -C "$WORK/before/HJCache"
rsync -a --exclude .git --exclude 'Example/Pods' --exclude '.build' --exclude 'xcuserdata' "$REPO/" "$WORK/after/HJCache/"

# Same benchmark code and project on both sides.
rm -rf "$WORK/before/HJCache/Example-Swift"
rsync -a --exclude 'xcuserdata' "$REPO/Example-Swift/" "$WORK/before/HJCache/Example-Swift/"
if [[ ! -f "$WORK/before/HJCache/Package.swift" ]]; then
    # Refs before SwiftPM support (<= 2.0.2) cannot be built by the Example-Swift project
    # (no Package.swift; 2.0.2 also decodes images with YYImage).
    echo "error: $BASE_REF has no Package.swift. Compare against a ref from 2.1.0 on." >&2
    exit 2
fi

ONLY_ARGS=(-only-testing:HJCacheDemoBenchmarks)
if [[ -n "$HJ_BENCH_ONLY" ]]; then
    ONLY_ARGS=()
    for t in ${=HJ_BENCH_ONLY}; do
        # "testB01_..." (HJBenchmarkTests) or "OtherClass/testX" / "OtherClass"
        if [[ "$t" == test* ]]; then ONLY_ARGS+=(-only-testing:HJCacheDemoBenchmarks/HJBenchmarkTests/$t)
        else ONLY_ARGS+=(-only-testing:HJCacheDemoBenchmarks/$t); fi
    done
fi

run_xcodebuild() { # side log
    (cd "$WORK/$1/HJCache/Example-Swift" && xcodebuild test \
            -project HJCacheDemo.xcodeproj -scheme HJCacheBenchmarks \
            -destination "$DEST" "${SIGN_ARGS[@]}" \
            -derivedDataPath "$WORK/dd-$1" -clonedSourcePackagesDirPath "$WORK/spm" \
            "${ONLY_ARGS[@]}" > "$2" 2>&1)
}

run_side() { # side round
    local side=$1 round=$2 log="$WORK/log-$1-$2.txt"
    # the machine's load (1 min average) before each run: a loaded machine slows the simulator, and the host side
    # of a device run; printed with the results
    local load=$(sysctl -n vm.loadavg | awk '{print $2}')
    echo "$side $round $load" >> "$WORK/load.txt"
    echo "  round $round: $side ... (load $load)"
    if ! run_xcodebuild "$side" "$log" && ! has_results "$log"; then
        # one retry: package resolution and device connections fail now and then for reasons outside the code
        echo "  xcodebuild failed for $side (round $round), retrying once"
        mv "$log" "$log.failed"
        if ! run_xcodebuild "$side" "$log" && ! has_results "$log"; then
            echo "xcodebuild failed for $side (round $round), see $log"; HJ_BENCH_KEEP=1; trap - EXIT; exit 1
        fi
    fi
    # A benchmark whose assertions fail (e.g. an older version that returns nothing, or lacks a method) ran, but its
    # numbers do not measure the same work: its values are kept as "failed", and the test is listed with the results.
    python3 - "$log" "$side" "$round" "$WORK" > "$WORK/res-$side-$round.txt" <<'EXTRACT'
import re, sys
log, side, rnd, work = sys.argv[1:]
pending, failed, seen = [], [], set()
def emit(line):
    if line not in seen:
        seen.add(line)
        print(line)
for line in open(log, errors='replace'):
    if line.startswith('BENCH|'):
        pending.append(line.strip())
    m = re.match(r"Test Case '-\[(\S+) (\S+)\]' (passed|failed)", line)
    if m:
        ok = m.group(3) == 'passed'
        for b in pending:
            parts = b.split('|')
            emit(b if ok or len(parts) != 4 else '|'.join(parts[:2] + ['failed', parts[3]]))
        if not ok: failed.append(f'{m.group(1)}/{m.group(2)}')
        pending = []
for b in pending: emit(b)
with open(f'{work}/failed.txt', 'a') as f:
    for t in failed: f.write(f'{side} {rnd} {t}\n')
EXTRACT
}

has_results() { # log: the tests ran (a test failed, not the build)
    grep -q '^BENCH|' "$1" && grep -q "Test Suite 'All tests'" "$1"
}

for r in $(seq 1 "$ROUNDS"); do
    run_side before "$r"
    run_side after "$r"
done

python3 - "$WORK" "$BASE_REF ($BASE_SHA)" <<'PY'
import glob, statistics, sys, collections
work, base = sys.argv[1], sys.argv[2]
vals = {'before': collections.defaultdict(list), 'after': collections.defaultdict(list)}
units = {}
failed_names = {}
for side in vals:
    for f in sorted(glob.glob(f'{work}/res-{side}-*.txt')):
        for line in open(f):
            parts = line.strip().split('|')
            if len(parts) != 4: continue
            _, name, value, unit = parts
            units[name] = unit
            if value == 'failed': failed_names.setdefault(side, set()).add(name)
            elif value != 'n/a': vals[side][name].append(float(value))
def med(xs): return statistics.median(xs) if xs else None
def fmt(x): return 'n/a' if x is None else f'{x:.3f}'
print(f'\n| benchmark | before: {base} | after: working tree | unit | before/after |')
print('|---|---|---|---|---|')
for name in sorted(units):
    b, a = med(vals['before'][name]), med(vals['after'][name])
    if b is None or a is None: ratio = '-'
    elif a == 0: ratio = '1.00x' if b == 0 else 'inf'
    else: ratio = f'{b / a:.2f}x'
    fb = 'failed' if b is None and name in failed_names.get('before', ()) else fmt(b)
    fa = 'failed' if a is None and name in failed_names.get('after', ()) else fmt(a)
    print(f'| {name} | {fb} | {fa} | {units[name]} | {ratio} |')
import os
if os.path.exists(f'{work}/failed.txt'):
    tests = sorted({(l.split()[2], l.split()[0]) for l in open(f'{work}/failed.txt')})
    print('\ntests that failed (their values are "failed"): ' + ', '.join(f'{t[0]} ({t[1]})' for t in tests))
loads = [l.split() for l in open(f'{work}/load.txt')] if __import__('os').path.exists(f'{work}/load.txt') else []
if loads:
    values = [float(l[2]) for l in loads]
    print(f'\nhost load (1 min average) before each run: min {min(values):.1f}, median {statistics.median(values):.1f}, max {max(values):.1f}')
    print('  ' + ', '.join(f'{l[0]}{l[1]}={l[2]}' for l in loads))
print('\nmedian of all rounds; each round is already the median of several repetitions.')
print('before/after > 1 means the working tree is faster (or uses less memory).')
PY
