#!/bin/bash
# termination.sh GODOT: what a game gets to do when Linux sends it SIGTERM. Build the project first.
set -u
godot=$1
project=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=0

# check KIND SIGNALS EXIT_CODE SAVED LONGEST_SECONDS
check() {
	local kind=$1 signals=$2 expected="exit $3, $4" save="$work/$1.save" log="$work/$1.log"
	"$godot" --headless --path "$project" res://termination.tscn -- "--kind=$kind" "--save=$save" >"$log" 2>&1 &
	local pid=$!
	for _ in $(seq 300); do
		grep -q '^READY' "$log" && break
		sleep 0.1
	done

	local start=$SECONDS
	for _ in $(seq "$signals"); do
		kill -TERM "$pid" 2>/dev/null
		sleep 0.5
	done
	(sleep 30 && kill -KILL "$pid") 2>/dev/null &
	local guard=$!
	wait "$pid" 2>/dev/null
	local result="exit $?, $([ -e "$save" ] && echo saved || echo 'not saved')" seconds=$((SECONDS - start))
	pkill -P "$guard" 2>/dev/null
	kill "$guard" 2>/dev/null

	if [ "$result" = "$expected" ] && [ "$seconds" -le "$5" ] && ! grep -q '^Crash' "$log"; then
		echo "OK $kind: $result after $seconds s"
	else
		echo "FAILED $kind: $result after $seconds s, expected $expected within $5 s"
		failed=1
	fi
}

check save 1 0 saved 5
check save_later 1 0 saved 5
check refuse 2 143 'not saved' 3 # The second signal ends a game that doesn't want to quit.
check frozen 1 142 'not saved' 13 # Nobody answers, so SIGALRM ends it after 10 seconds.
exit $failed
