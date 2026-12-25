#!/bin/bash
#
# Runs the App Group scenarios of the examples (docs/APP-GROUP.md) on a connected, unlocked iPhone (iOS 26.6 or later) and prints what happened.
#
#   Scripts/test-on-device.sh <device udid> [rounds, default 3] [scenarios, default all]
#
#   Three scenarios need a hand, and only run if they are named: widget (put the widget of the app on the home screen
#   before), action (choose HJCache in the share sheet), action-outside (share something in another app with HJCache).
#
#   Ends with PASS or FAIL for each run, and with status 1 if one failed: wrong or missing data, a result that is missing
#   (the scenario did not end in time), or a process that was killed in the background.
#
#   HJ_EXAMPLE              Example-Swift (default) or Example, which needs `pod install` before
#   HJ_BACKGROUND_SECONDS   how long the app stays in the background, default 38: the system gives about 26 s to run,
#                           and suspends the process about 5 s after that
#   HJ_DERIVED_DATA         default: a directory in $TMPDIR
#
# The first build makes a provisioning profile with the App Group (-allowProvisioningUpdates) for DEVELOPMENT_TEAM of
# the project. Both examples have the same bundle id: one takes the place of the other on the phone.
#
set -eo pipefail
cd "$(dirname "$0")/.."

DEVICE=$1
ROUNDS=${2:-3}
SCENARIOS=("${@:3}")
[[ -n "$DEVICE" ]] || { sed -n '3,21p' "$0"; exit 2; }
[[ ${#SCENARIOS[@]} -gt 0 ]] || SCENARIOS=(existing new clear follow media sdwebimage observe suspended killed-writing killed-once background background-both killed)
SECONDS_IN_BACKGROUND=${HJ_BACKGROUND_SECONDS:-38}
EXAMPLE=${HJ_EXAMPLE:-Example-Swift}
case $EXAMPLE in
    Example-Swift) PROJECT=(-project Example-Swift/HJCacheDemo.xcodeproj) ;;
    Example) PROJECT=(-workspace Example/HJCacheDemo.xcworkspace) ;;
    *) echo "HJ_EXAMPLE: Example-Swift or Example"; exit 2 ;;
esac
DERIVED=${HJ_DERIVED_DATA:-${TMPDIR:-/tmp}/HJCacheDemo-$EXAMPLE}
BUNDLE=navy.HJCacheSwift
LOG=$(mktemp -d)/appgroup.log
STAMP=$(date +%H%M%S)

open_app() { xcrun devicectl device process launch --device "$DEVICE" --quiet "$@" > /dev/null; }
launch() { # <scenario> <run> [check]
    local check=""
    [[ -z "$3" ]] || check=", \"HJ_CHECK\": \"1\""
    open_app --terminate-existing -e "{\"HJ_SCENARIO\": \"$1\", \"HJ_RUN\": \"$2\"$check}" $BUNDLE
}
copy_log() {
    xcrun devicectl device copy from --device "$DEVICE" --quiet --domain-type appDataContainer --domain-identifier $BUNDLE \
        --source Documents/appgroup.log --destination "$LOG" > /dev/null
}
# waits until the log has a line of the run that matches, for at most 3 minutes
wait_for() { # <run> <pattern>
    for _ in $(seq 60); do
        sleep 3
        ! { copy_log 2> /dev/null && grep -F "[$1]" "$LOG" | grep -qE "$2"; } || return 0
    done
    echo "$1: not finished"
}
# What each run must have logged, and what must not be in it. Prints PASS or FAIL.
judge() { # <scenario> <run>
    local lines pattern why="" must=() must_not=("error:" "cannot be (created|opened)" "did not (begin|refresh)" "no answer to" "was not killed"
        "there is no (widget|window)" "no App Group container" "writable: false" "(^|[^0-9])[1-9][0-9]* (failed|wrong|old)([^a-z]|$)")
    lines=$(grep -F "[$2]" "$LOG" | sed "s/^\[[^]]*\] //" || true)
    case $1 in
        existing | new) must=("^app: [0-9]+ writes, 0 failed" "^extension: [0-9]+ writes, 0 failed") ;;
        clear) must=("^app: cleared" "^extension: [0-9]+ writes, 0 failed" "^check: .*writable: true") ;;
        follow) must=("^app: [1-9][0-9]* reads, 0 old, .*last 3000 of 3000" "^extension: counted to 3000, 0 failed") ;;
        media) must=("^extension: counted .* 0 failed" "^app: counted .* 0 failed" "^app: [1-9][0-9]* reads of each.*(last 400.*){4}"
            "^extension: [1-9][0-9]* reads of each.*(last 400.*){4}" "^app: still finds 0 of 4" "^extension: still finds 0 of 4") ;;
        sdwebimage) must=("^app: loaded 40 images from their address, 0 from the cache" "^extension: loaded 0 images from their address, 40 from the cache"
            "^extension: loaded 40 images from their address, 0 from the cache" "^app: loaded 0 images from their address, 40 from the cache"
            "^extension: counted to 400, 0 failed" "^app: counted to 400, 0 failed"
            "^app: [1-9][0-9]* queries, 0 old, .*last 400 of 400" "^extension: [1-9][0-9]* queries, 0 old, .*last 400 of 400"
            "^app: still finds 0 of 41" "^extension: still finds 0 of 41") ;;
        observe) must=("heard 40 of 40" "^app: heard of the counter .* it was 3000 of 3000" "^app: the extension ended; .* it was 3000 of 3000") ;;
        suspended | action-outside) must=("^app: did not run for ([2-9]|[1-9][0-9]+)\.[0-9] s" "^app: heard [0-9]+ times before, [1-9][0-9]* times after it; .*last step 300 of 300") ;;
        killed-writing) must=("killed [1-9][0-9]* times, .*old value in memory 0 times, after the next write 0 times; last change not heard of 0 times; counter went back 0 times") ;;
        killed-once) must=("killed [1-9][0-9]* times, [1-9][0-9]* times after its change was stored; not heard of 0 times") ;;
        widget | action) must=("^app: [0-9]+ writes, 0 failed" "^extension: [0-9]+ writes, 0 failed" "^$1: [0-9]+ writes, 0 failed"
            "^app: [1-9][0-9]* reads, 0 old, .*last 3000 of 3000" "^$1: counted to 3000, 0 failed") ;;
        background | background-both | killed) must=("^check: acknowledged 0 missing, 0 wrong of [1-9]") ;;
        *) why="unknown scenario" ;;
    esac
    [[ $1 != widget ]] || must+=("not its answer, 0 of 40 times")
    case $1 in # those that leave their entries
        existing | new | widget | action | background | background-both | killed)
            must+=("^check: .*writable: true")
            must_not+=("^check: .*(^|[^0-9])[1-9][0-9]* missing" "[^0-9][1-9][0-9]* gone right after") ;;
    esac
    [[ "$KILLED" != *" $2 "* ]] || why="killed in the background"
    for pattern in "${must_not[@]}"; do
        [[ -n "$why" ]] || ! grep -qE "$pattern" <<< "$lines" || why=$(grep -m1 -E "$pattern" <<< "$lines")
    done
    for pattern in "${must[@]}"; do
        [[ -n "$why" ]] || grep -qE "$pattern" <<< "$lines" || why="no line like: $pattern"
    done
    if [[ -z "$why" ]]; then echo "PASS $2"; else echo "FAIL $2: $why"; return 1; fi
}
# "pid name" of the processes (app, extension) that run or are suspended
processes() {
    xcrun devicectl device info processes --device "$DEVICE" 2>/dev/null |
        sed -nE 's#^ *([0-9]+) .*/(HJCacheDemo(Extension)?) *$#\1 \2#p' | sort | tr '\n' ' '
}

echo "building $EXAMPLE ..."
xcodebuild build "${PROJECT[@]}" -scheme HJCacheDemo -configuration Release \
    -destination "id=$DEVICE" -derivedDataPath "$DERIVED" -allowProvisioningUpdates | grep -E "error:|warning: .*HJCache|\*\* BUILD"
xcrun devicectl device install app --device "$DEVICE" --quiet "$DERIVED/Build/Products/Release-iphoneos/HJCacheDemo.app" > /dev/null

KILLED=" "; RUNS=()
for round in $(seq "$ROUNDS"); do
    for scenario in "${SCENARIOS[@]}"; do
        run="$STAMP-$scenario-$round"
        RUNS+=("$scenario $run")
        launch "$scenario" "$run"
        if [[ $scenario == background* ]]; then
            sleep 5
            before=$(processes)
            open_app com.apple.Preferences # another app in front
            sleep "$SECONDS_IN_BACKGROUND"
            after=$(processes)
            [[ -n "$before" ]] || { echo "$run: the app did not start"; exit 1; }
            if [[ "$before" == "$after" ]]; then echo "$run: suspended, not killed ($after)"
            else KILLED+="$run "; echo "$run: KILLED (before: $before, after: ${after:-none})"; fi
        elif [[ $scenario == media || $scenario == sdwebimage ]]; then
            sleep 30
        elif [[ $scenario == suspended ]]; then
            sleep 5
            open_app com.apple.Preferences
            sleep 25
            open_app $BUNDLE # in front again
            sleep 6
        elif [[ $scenario == killed-writing || $scenario == killed-once ]]; then
            sleep 65
        elif [[ $scenario == widget ]]; then
            wait_for "$run" "widget: counted|no answer to countUp|did not (begin|refresh)|there is no widget"
        elif [[ $scenario == action ]]; then
            echo "$run: choose HJCache in the share sheet on the phone"
            wait_for "$run" "share sheet closed|did not begin"
        elif [[ $scenario == action-outside ]]; then
            sleep 3
            open_app com.apple.mobilesafari
            echo "$run: wait 40 seconds, share the page in Safari with HJCache, wait until it closes, and open the app again"
            wait_for "$run" "action: counted|no answer"
        elif [[ $scenario == observe ]]; then
            sleep 18
        else
            sleep 7
        fi
        launch "$scenario" "$run" check
        sleep 4
    done
done

copy_log
echo; grep -F "[$STAMP-" "$LOG" || true
echo
failed=0
for each in "${RUNS[@]}"; do judge ${each} || failed=$((failed + 1)); done
echo "failed: $failed of ${#RUNS[@]}"
[[ $failed == 0 ]]
