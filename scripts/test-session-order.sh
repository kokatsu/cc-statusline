#!/bin/sh
set -eu

binary=${1:-zig-out/bin/cc-statusline}
root=$(mktemp -d)
CLAUDE_CONFIG_DIR=$root
export CLAUDE_CONFIG_DIR CC_STATUSLINE_SHOW_COST=1
trap 'rm -rf "$root"' EXIT
project=$CLAUDE_CONFIG_DIR/projects/p
mkdir -p "$project"
touch "$project/s.jsonl" "$project/other.jsonl"

payload() {
    printf '{"session_id":"%s","transcript_path":"%s/%s.jsonl","cost":{"total_cost_usd":%s,"total_duration_ms":10}' \
        "$1" "$project" "$1" "$2"
    if [ -n "${3:-}" ]; then printf ',"rate_limits":{"five_hour":{"used_percentage":10,"resets_at":%s}}' "$3"; fi
    printf '}'
}

report() {
    payload "$@" | "$binary"
}

launch() {
    payload "$1" "$2" "${4:-}" > "$3.in"
    "$binary" < "$3.in" > "$3" 5>&- 8>&- &
    job=$!
}

wait_for_lock_or_exit() {
    while [ -r "/proc/$1/wchan" ]; do
        case $(cat "/proc/$1/wchan" 2>/dev/null) in *lock*) return;; esac
        case $(cat "/proc/$1/stat" 2>/dev/null) in *') Z '*) return;; esac
        sleep 0.005
    done
}

expect_today() {
    if ! sed 's/\x1b\[[0-9;]*m//g' "$2" | grep -Fq "\$$1 today"; then
        cat "$2" >&2
        exit 1
    fi
}

report s 0 > /dev/null
report s 0.10 > "$CLAUDE_CONFIG_DIR/paid"
expect_today 0.10 "$CLAUDE_CONFIG_DIR/paid"

# The writer opens only once the zero report has entered the cache read.
cache=$CLAUDE_CONFIG_DIR/statusline-cache.bin
rm "$cache"
mkfifo "$cache"
report s 0 > "$CLAUDE_CONFIG_DIR/reset" &
reset=$!
exec 3>"$cache"
rm "$cache"
status=0
flock -n -E 75 "$CLAUDE_CONFIG_DIR/statusline-unlogged/s.bin.lock" true || status=$?
report other 0 > "$CLAUDE_CONFIG_DIR/other"
(
    exec 3>&-
    report s 0.25 > "$CLAUDE_CONFIG_DIR/resume"
) &
resume=$!
exec 3>&-
wait "$reset"
wait "$resume"

[ "$status" = 75 ] || { echo 'Session was unlocked during its scan' >&2; exit 1; }
expect_today 0.10 "$CLAUDE_CONFIG_DIR/other"
expect_today 0.35 "$CLAUDE_CONFIG_DIR/resume"
report s 0.25 > "$CLAUDE_CONFIG_DIR/replay"
expect_today 0.35 "$CLAUDE_CONFIG_DIR/replay"

# Stop the first waiter before unlocking. A later report must still account
# for its genuine reset. Killing an intervening waiter must not bypass it.
lock=$CLAUDE_CONFIG_DIR/statusline-unlogged/s.bin.lock
report s 0.40 > "$root/paid"
expect_today 0.50 "$root/paid"
exec 8>"$lock"
flock -x 8
launch s 0 "$root/first"
first=$job
wait_for_lock_or_exit "$first"
kill -STOP "$first"
launch s 0 "$root/cancelled"
middle=$job
wait_for_lock_or_exit "$middle"
launch s 0.25 "$root/last"
last=$job
wait_for_lock_or_exit "$last"
kill -KILL "$middle"
wait "$middle" 2>/dev/null || :
flock -u 8
exec 8>&-
kill -CONT "$first"
wait "$first"
wait "$last"
report s 0.25 > "$root/replay"
expect_today 0.75 "$root/last"
expect_today 0.75 "$root/replay"

for mode in standalone report; do
    CLAUDE_CONFIG_DIR=$root/$mode
    project=$CLAUDE_CONFIG_DIR/projects/p
    mkdir -p "$project"
    touch "$project/a.jsonl" "$project/b.jsonl"
    report a 0 > /dev/null
    report b 0 > /dev/null
    states=$CLAUDE_CONFIG_DIR/statusline-unlogged
    # Pause on the first ledger while the second ledger's correction moves to the log.
    first_state=$(ls -U "$states" | sed -n '/\.bin$/ {s/\.bin$//;p;q;}')
    case "$first_state" in a) active=b;; b) active=a;; *) exit 1;; esac
    report "$active" 0.30 > "$root/paid"
    expect_today 0.30 "$root/paid"
    pipe=$states/$first_state.bin.receipt
    mkfifo "$pipe"
    if [ "$mode" = standalone ]; then
        "$binary" < /dev/null > "$root/earlier" &
        earlier=$!
    else
        launch "$active" 0.30 "$root/earlier"
        earlier=$job
    fi
    exec 5>"$pipe"
    rm "$pipe"
    stamp=$(date -u '+%Y-%m-%dT%H:%M:%S.%3NZ')
    printf '{"timestamp":"%s","requestId":"only","message":{"id":"only","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}\n' "$stamp" >> "$project/$active.jsonl"
    rm "$CLAUDE_CONFIG_DIR/statusline-cache.bin"
    launch "$active" 0.30 "$root/later"
    later=$job
    wait_for_lock_or_exit "$later"
    exec 5>&-
    wait "$earlier"
    wait "$later"
    report "$active" 0.30 > "$root/replay"
    for display in earlier later replay; do expect_today 0.30 "$root/$display"; done
done

# A standalone scan can finish after another session publishes a new cache.
# Supply the saved cache through the FIFO so that the first scan sees exactly
# the earlier prices, regardless of how fast the processes run.
CLAUDE_CONFIG_DIR=$root/stale
project=$CLAUDE_CONFIG_DIR/projects/p
mkdir -p "$project"
touch "$project/s.jsonl"
report s 0 > /dev/null
report s 0.30 > "$root/paid"
expect_today 0.30 "$root/paid"
cache=$CLAUDE_CONFIG_DIR/statusline-cache.bin
mv "$cache" "$root/saved-cache"
mkfifo "$cache"
"$binary" < /dev/null > "$root/stale-view" &
earlier=$!
exec 5>"$cache"
rm "$cache"
stamp=$(date -u '+%Y-%m-%dT%H:%M:%S.%3NZ')
printf '{"timestamp":"%s","requestId":"only","message":{"id":"only","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}\n' "$stamp" >> "$project/s.jsonl"
report s 0.30 > "$root/later"
expect_today 0.30 "$root/later"
cat "$root/saved-cache" >&5
exec 5>&-
wait "$earlier"
expect_today 0.30 "$root/stale-view"

# B sees A's late log while A is waiting. Its display uses the scan, but
# only A can commit its new counter and decide whether this was new spend.
for total in 0.30 0.60; do
    CLAUDE_CONFIG_DIR=$root/owner-$total
    project=$CLAUDE_CONFIG_DIR/projects/p
    mkdir -p "$project/a/subagents/workflows/w"
    touch "$project/a.jsonl" "$project/b.jsonl"
    report a 0 > /dev/null
    report b 0 > /dev/null
    report a 0.30 > "$root/paid"
    expect_today 0.30 "$root/paid"
    states=$CLAUDE_CONFIG_DIR/statusline-unlogged
    cp "$states/a.bin" "$root/baseline-a"
    exec 8>"$states/a.bin.lock"
    flock -x 8
    launch a "$total" "$root/owner"
    wait_for_lock_or_exit "$job"
    stamp=$(date -u '+%Y-%m-%dT%H:%M:%S.%3NZ')
    printf '{"timestamp":"%s","requestId":"a","message":{"id":"a","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}\n' "$stamp" > "$project/a/subagents/workflows/w/agent.jsonl"
    rm "$CLAUDE_CONFIG_DIR/statusline-cache.bin"
    report b 0 > "$root/other"
    "$binary" </dev/null > "$root/owner-standalone"
    expect_today 0.30 "$root/other"
    expect_today 0.30 "$root/owner-standalone"
    cmp "$states/a.bin" "$root/baseline-a"
    flock -u 8
    exec 8>&-
    wait "$job"
    expect_today "$total" "$root/owner"
    "$binary" </dev/null > "$root/replay"
    expect_today "$total" "$root/replay"
done

# Both proposed windows are still live. Release the older scan only after
# the newer window is visible, then read without any window hint.
CLAUDE_CONFIG_DIR=$root/windows
project=$CLAUDE_CONFIG_DIR/projects/p
mkdir -p "$project"
now=$(date +%s)
old_end=$((now + 60))
new_end=$((now + 18000 - 60))
for item in a b; do
    case "$item" in a) at=$((now-600)); tokens=100000;; b) at=$now; tokens=10000;; esac
    stamp=$(date -u -d "@$at" '+%Y-%m-%dT%H:%M:%S.000Z')
    printf '{"timestamp":"%s","requestId":"%s","message":{"id":"%s","model":"claude-sonnet-4-6","usage":{"input_tokens":%s}}}\n' "$stamp" "$item" "$item" "$tokens" > "$project/$item.jsonl"
done
report a 0.30 "$old_end" > /dev/null
cache=$CLAUDE_CONFIG_DIR/statusline-cache.bin
mv "$cache" "$root/window-cache"
mkfifo "$cache"
launch a 0.30 "$root/old-window" "$old_end"
older=$job
exec 5>"$cache"
rm "$cache"
report b 0.03 "$new_end" > "$root/new-window"
cat "$root/window-cache" >&5
exec 5>&-
wait "$older"
rm "$cache"
"$binary" </dev/null > "$root/window-replay"
for display in new-window old-window window-replay; do
    sed 's/\x1b\[[0-9;]*m//g' "$root/$display" | grep -Fq '$0.03 block'
done

CLAUDE_CONFIG_DIR=$root/permissions
project=$CLAUDE_CONFIG_DIR/projects/p
mkdir -p "$project" "$CLAUDE_CONFIG_DIR/statusline-unlogged"
touch "$project/s.jsonl"
chmod 0555 "$CLAUDE_CONFIG_DIR"
report s 0 > /dev/null
report s 0.25 > "$root/paid"
"$binary" </dev/null > "$root/replay"
chmod 0755 "$CLAUDE_CONFIG_DIR"
expect_today 0.25 "$root/paid"
expect_today 0.25 "$root/replay"
test -f "$CLAUDE_CONFIG_DIR/statusline-unlogged/s.bin"

# A writable ledger can consume a delayed charge even when the cached total
# cannot be replaced. Subsequent readers must see the charge in the log.
CLAUDE_CONFIG_DIR=$root/old-cache
project=$CLAUDE_CONFIG_DIR/projects/p
mkdir -p "$project"
touch "$project/s.jsonl"
report s 0 > /dev/null
report s 0.30 > "$root/paid"
expect_today 0.30 "$root/paid"
test -f "$CLAUDE_CONFIG_DIR/statusline-cache.bin"
chmod 0555 "$CLAUDE_CONFIG_DIR"
stamp=$(date -u '+%Y-%m-%dT%H:%M:%S.%3NZ')
printf '{"timestamp":"%s","requestId":"s","message":{"id":"s","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}\n' "$stamp" >> "$project/s.jsonl"
report s 0.30 > "$root/owner"
"$binary" </dev/null > "$root/readonly-standalone"
chmod 0755 "$CLAUDE_CONFIG_DIR"
"$binary" </dev/null > "$root/rebuilt"
"$binary" </dev/null > "$root/cached"
for display in owner readonly-standalone rebuilt cached; do expect_today 0.30 "$root/$display"; done
