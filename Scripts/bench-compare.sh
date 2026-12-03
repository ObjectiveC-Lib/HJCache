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
#     HJ_BENCH_DEVICE  simulator name (default: "iPhone 18 Pro")
#     HJ_BENCH_ONLY    run only these tests, e.g. "testB05_ReadLatencyDuring64MBWrite testB09_Remove1000WhileReading"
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
DEVICE=${HJ_BENCH_DEVICE:-"iPhone 18 Pro"}

cd "$REPO"
BASE_SHA=$(git rev-parse --short "$BASE_REF")
WORK=$(mktemp -d "${TMPDIR:-/tmp}/hjcache-bench.XXXXXX")
[[ -n "$HJ_BENCH_KEEP" ]] || trap 'rm -rf "$WORK"' EXIT
echo "before: $BASE_REF ($BASE_SHA)   after: working tree   rounds: $ROUNDS   device: $DEVICE"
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
    for t in ${=HJ_BENCH_ONLY}; do ONLY_ARGS+=(-only-testing:HJCacheDemoBenchmarks/HJBenchmarkTests/$t); done
fi

run_side() { # side round
    local side=$1 round=$2 log="$WORK/log-$1-$2.txt"
    echo "  round $round: $side ..."
    if ! (cd "$WORK/$side/HJCache/Example-Swift" && xcodebuild test \
            -project HJCacheDemo.xcodeproj -scheme HJCacheBenchmarks \
            -destination "platform=iOS Simulator,name=$DEVICE" \
            -derivedDataPath "$WORK/dd-$side" -clonedSourcePackagesDirPath "$WORK/spm" \
            "${ONLY_ARGS[@]}" > "$log" 2>&1); then
        echo "xcodebuild failed for $side (round $round), see $log"; HJ_BENCH_KEEP=1; trap - EXIT; exit 1
    fi
    grep -E '^BENCH\|' "$log" | sort -u > "$WORK/res-$side-$round.txt"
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
for side in vals:
    for f in sorted(glob.glob(f'{work}/res-{side}-*.txt')):
        for line in open(f):
            parts = line.strip().split('|')
            if len(parts) != 4: continue
            _, name, value, unit = parts
            units[name] = unit
            if value != 'n/a': vals[side][name].append(float(value))
def med(xs): return statistics.median(xs) if xs else None
def fmt(x): return 'n/a' if x is None else f'{x:.3f}'
print(f'\n| benchmark | before: {base} | after: working tree | unit | before/after |')
print('|---|---|---|---|---|')
for name in sorted(units):
    b, a = med(vals['before'][name]), med(vals['after'][name])
    if b is None or a is None: ratio = '-'
    elif a == 0: ratio = '1.00x' if b == 0 else 'inf'
    else: ratio = f'{b / a:.2f}x'
    print(f'| {name} | {fmt(b)} | {fmt(a)} | {units[name]} | {ratio} |')
print('\nmedian of all rounds; each round is already the median of several repetitions.')
print('before/after > 1 means the working tree is faster (or uses less memory).')
PY
