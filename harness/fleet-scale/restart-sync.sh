#!/usr/bin/env bash
# =============================================================================
# SPDX-FileCopyrightText: 2016 - 2026 Leapsight
# SPDX-License-Identifier: Apache-2.0
# =============================================================================
#
# Registry sync after a node restart under a session-open storm, on the Fly
# fleet. Copied from release-gate.sh; shares its apps, image and LG runner.
#
#   ./harness/fleet-scale/restart-sync.sh <RUN>              # setup + probe test only
#   APPROVED=1 ./harness/fleet-scale/restart-sync.sh <RUN>   # the measured run
#
# Without APPROVED=1 the script deploys, checks that the sampler runs on one
# node, and stops. It starts no load. Every machine in both apps is stopped
# on any exit.
#
# Load: PUB_VUS_TOTAL publishers, one topic each, already publishing when
# SUB_VUS_TOTAL subscriber sessions ramp up over SUB_RAMP, each subscribing
# to SUBS_PER_USER of those topics. RESTART_AT seconds into the subscriber
# ramp the greatest machine id is restarted (RESTART_MODE=graceful|kill|none).
#
# Measurement: probes/sync_sampler.erl runs on every node and writes one
# sample per second. It is started on the victim again as soon as the
# restarted node answers, so the first seconds of its boot are not sampled.
# Samples land in out/<RUN>_samples_<machine>.log.
# =============================================================================
set -uo pipefail

if [ "${BASH_VERSINFO:-0}" -lt 4 ]; then
    echo "ERROR: bash >= 4 required (found ${BASH_VERSION:-?})." >&2
    exit 1
fi
[ $# -eq 1 ] || { echo "usage: $0 <RUN>" >&2; exit 1; }

RUN=$1
FS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$FS/../.." && pwd)"
OUT=$FS/out
PROBES=$FS/probes
APP=bondy-fleet-1
LG_APP=bondy-fleet-lg
export FLY_ORG="${FLY_ORG:-leapsight}"

NODES="${NODES:-3}"
PUB_VUS_TOTAL="${PUB_VUS_TOTAL:-10000}"
SUB_VUS_TOTAL="${SUB_VUS_TOTAL:-2000}"
SUBS_PER_USER="${SUBS_PER_USER:-400}"
SUB_RAMP="${SUB_RAMP:-300s}"
SUB_HOLD="${SUB_HOLD:-300s}"
SUB_DELAY_SECS="${SUB_DELAY_SECS:-60}"
RESTART_AT="${RESTART_AT:-100}"
# Nominal delivery rate = SUB_VUS_TOTAL x SUBS_PER_USER / PUB_INTERVAL: every
# topic has one publisher, so the publisher count does not change it.
PUB_INTERVAL_MS="${PUB_INTERVAL_MS:-1000}"
RESTART_MODE="${RESTART_MODE:-graceful}"
# IDLE=1: no load generators. Restart the victim on a quiet cluster and
# collect its log, to see which instances bootstrap and why.
IDLE="${IDLE:-0}"
IDLE_SETTLE="${IDLE_SETTLE:-90}"
IDLE_AFTER="${IDLE_AFTER:-120}"
# SEED_USERS=N (idle runs): add N password users to the fleet realm on the
# first node before the restart, and wait until every node has them.
SEED_USERS="${SEED_USERS:-0}"
SEED_WORKERS="${SEED_WORKERS:-32}"
REALM=com.leapsight.fleet
MARKER=/bondy/data/restart_marker
SAMPLES=/tmp/rib_samples.log
cd "$ROOT"

ts() { date -u +%H:%M:%SZ; }
say() { echo "[$(ts)] ### $*"; }
machines() { fly machines list -a $APP --json | jq -r '.[]|select(.state=="started")|.id' | sort; }
ip_of() { fly machines list -a $APP --json | jq -r --arg m "$1" '.[]|select(.id==$m)|.private_ip'; }
# `fly ssh console` reads stdin, so every call takes it from /dev/null.
evalf() {
    local M=$1 F=$2
    local IP; IP=$(ip_of "$M")
    local B64; B64=$(base64 < "$F" | tr -d '\n')
    fly ssh console -a $APP --machine "$M" \
        -C "sh -c 'echo $B64 | base64 -d > /tmp/probe.erl; env HOME=/bondy BONDY_ERL_NODENAME=bondy@$IP /bondy/bin/bondy-connect eval \"\$(cat /tmp/probe.erl)\"'" \
        2>&1 < /dev/null | tr -d '\r' | grep -vE '^\s*$|^Connecting to'
}
sh_on() {
    local M=$1; shift
    fly ssh console -a $APP --machine "$M" -C "sh -c '$*'" 2>&1 < /dev/null \
        | tr -d '\r' | grep -vE '^Connecting to'
}
# The sampler's eval returns the pid it spawned, or `already_running`.
SAMPLER="$PROBES/sync_sampler.erl"
if [ "$IDLE" = "1" ]; then
    SAMPLER=$(mktemp)
    sed 's/^All = false,$/All = true,/' "$PROBES/sync_sampler.erl" >| "$SAMPLER"
    grep -q '^All = true,$' "$SAMPLER" || { echo "sampler rewrite failed" >&2; exit 1; }
fi
start_sampler() { evalf "$1" "$SAMPLER" | grep -qE '^<.+>$|already_running'; }
# Fly keeps only the last 100 log lines, so the node log is streamed for the
# whole run instead of fetched at the end.
start_logs() { fly logs -a $APP >| "$OUT/${RUN}_flylogs.log" 2>&1 & LOGS=$!; }
restart_victim() {
    # The data directory must survive the restart (it does not without a
    # volume); the marker is checked after the node is back.
    sh_on "$VICTIM" "date > $MARKER; du -sh /bondy/data"
    say "RESTART victim $VICTIM ($RESTART_MODE) epoch_ms=$(( $(date +%s) * 1000 ))"
    if [ "$RESTART_MODE" = "kill" ]; then
        fly machine stop -s SIGKILL "$VICTIM" -a $APP; fly machine start "$VICTIM" -a $APP
    else
        # `fly machine restart` sends SIGINT by default, which ends the VM at
        # once (the release runs `erl +Bd`): runs up to T6r were hard stops.
        fly machine restart -s SIGTERM --time 30 "$VICTIM" -a $APP
    fi
    say "restart command returned exit=$?"
    for i in $(seq 1 60); do
        if start_sampler "$VICTIM"; then
            say "sampler running again on victim epoch_ms=$(( $(date +%s) * 1000 ))"
            break
        fi
        sleep 2
    done
    # The gate probe's file and process went with the reboot.
    [ -n "${GATE:-}" ] && evalf "$VICTIM" "$GATE" >/dev/null
    say "marker after restart: $(sh_on "$VICTIM" "cat $MARKER" | head -1)"
}
fetch_samples() {
    for M in "$@"; do
        # base64: a printed origin id can hold a control byte that ends the
        # ssh stream early.
        sh_on "$M" "base64 -w0 $SAMPLES" | base64 -d >| "$OUT/${RUN}_samples_$M.log"
        say "samples $M: $(wc -l < "$OUT/${RUN}_samples_$M.log" | tr -d ' ') rows"
    done
}
seed_users() {
    local M=$1 P; P=$(mktemp)
    sed -e "s/@@REALM@@/$REALM/" -e "s/@@FROM@@/1/" -e "s/@@TO@@/$SEED_USERS/" \
        -e "s/@@WORKERS@@/$SEED_WORKERS/" -e "s/@@PASS@@/fleet-load-pass/" \
        "$PROBES/seed_users.erl" >| "$P"
    sh_on "$M" "rm -f /tmp/seed_users.log"
    say "seeding $SEED_USERS users on $M: $(evalf "$M" "$P" | tail -1)"
    for i in $(seq 1 360); do
        LAST=$(sh_on "$M" "tail -1 /tmp/seed_users.log" | cut -c1-200)
        case "$LAST" in
            *done*|*crashed*) break ;;
        esac
        [ $(( i % 6 )) -eq 0 ] && say "seed: $LAST"
        sleep 10
    done
    sh_on "$M" "cat /tmp/seed_users.log" >| "$OUT/${RUN}_seed.log"
    say "seed result: $LAST"
    case "$LAST" in *done*) ;; *) return 1 ;; esac
    # Every node must hold the first, a middle and the last user.
    P=$(mktemp)
    echo "[element(1, bondy_rbac_user:lookup(<<\"$REALM\">>, <<\"user\", (integer_to_binary(I))/binary>>)) || I <- [1, $(( SEED_USERS / 2 )), $SEED_USERS]]." >| "$P"
    for i in $(seq 1 120); do
        OKS=0
        for N in "${ALL[@]}"; do
            [ "$(evalf "$N" "$P" | tail -1 | tr -d ' ')" = "[ok,ok,ok]" ] && OKS=$(( OKS + 1 ))
        done
        [ "$OKS" -eq "${#ALL[@]}" ] && { say "all nodes hold the seeded users epoch_ms=$(( $(date +%s) * 1000 ))"; return 0; }
        sleep 10
    done
    say "SEEDED USERS DID NOT REACH EVERY NODE"; return 1
}
stop_all() {
    [ -n "${LOGS:-}" ] && kill "$LOGS" 2>/dev/null
    say "stopping all machines"
    for A in $APP $LG_APP; do
        for M in $(fly machines list -a $A --json | jq -r '.[]|select(.state!="stopped")|.id'); do
            fly machine stop "$M" -a $A >/dev/null 2>&1 && echo "  stopped $A $M"
        done
    done
}
trap stop_all EXIT

mkdir -p "$OUT"
say "git $(git rev-parse --short HEAD) dirty=$(git status --porcelain | wc -l | tr -d ' ')"
# fly.toml mounts a `bondy_data` volume; Fly does not create it on deploy.
# Field names and states are matched loosely: an exact match on `.name` and
# `.state` counted zero in runs T4a/T4b and three more volumes were created
# each time.
HAVE=$(fly volumes list -a $APP --json \
    | jq '[.[]|select(((.name // .Name) == "bondy_data") and (((.state // .State // "") | test("destroy")) | not))]|length')
# A plain `seq A B` counts DOWN when A > B, which created extra volumes.
for (( i = ${HAVE:-0} + 1; i <= NODES; i++ )); do
    fly volume create bondy_data --region "${FLY_REGION:-lhr}" --size 10 -a $APP --yes >/dev/null \
        || { say "VOLUME CREATE FAILED"; exit 1; }
    say "created volume $i of $NODES"
done
say "deploy $APP with $NODES nodes (remote build)"
NODES=$NODES "$FS/run-fleet.sh" || { say "DEPLOY FAILED"; exit 1; }

ALL=($(machines))
[ "${#ALL[@]}" -eq "$NODES" ] || { say "expected $NODES started machines, got ${#ALL[@]}"; exit 2; }
VICTIM=${ALL[$(( ${#ALL[@]} - 1 ))]}

say "tripwires + identity (pre)"
"$FS/check-tripwires.sh"; TW=$?
[ "$TW" -eq 0 ] || { say "FLEET NOT FIT (tripwires exit=$TW)"; exit 2; }

say "sampler test on ${ALL[0]}"
sh_on "${ALL[0]}" "rm -f $SAMPLES"
start_sampler "${ALL[0]}" || { say "SAMPLER DID NOT START"; evalf "${ALL[0]}" "$PROBES/sync_sampler.erl"; exit 2; }
sleep 5
ROWS=$(sh_on "${ALL[0]}" "wc -l < $SAMPLES" | tr -d ' ')
say "sampler rows after 5s: $ROWS"
sh_on "${ALL[0]}" "tail -1 $SAMPLES" | cut -c1-6000
[ "${ROWS:-0}" -ge 3 ] || { say "SAMPLER WROTE NO ROWS"; exit 2; }

if [ "${APPROVED:-0}" != "1" ]; then
    say "setup and probe test passed; no load started (APPROVED=1 runs it)"
    exit 0
fi

say "starting sampler on the other nodes"
for M in "${ALL[@]:1}"; do
    sh_on "$M" "rm -f $SAMPLES"
    start_sampler "$M" || { say "SAMPLER DID NOT START on $M"; exit 2; }
done

start_logs

if [ "$IDLE" = "1" ]; then
    if [ "$SEED_USERS" -gt 0 ]; then
        seed_users "${ALL[0]}" || exit 3
    fi
    say "idle run: settling ${IDLE_SETTLE}s"
    sleep "$IDLE_SETTLE"
    restart_victim
    sleep "$IDLE_AFTER"
    fetch_samples "${ALL[@]}"
    exit 0
fi

# The admission-gate probe: one row per second per node (probes/gate_sampler.erl).
GATE=$(mktemp); sed "s|@@OUT@@|/tmp/gate_samples.log|" "$PROBES/gate_sampler.erl" >| "$GATE"
for M in "${ALL[@]}"; do
    sh_on "$M" "rm -f /tmp/gate_samples.log"
    evalf "$M" "$GATE" | grep -qE '^<.+>$|already_running' || { say "GATE SAMPLER DID NOT START on $M"; exit 2; }
done
say "starting load: $PUB_VUS_TOTAL publishers, $SUB_VUS_TOTAL x $SUBS_PER_USER subscriptions"
LOG="$OUT/${RUN}_lg.log"
# NODES is this script's node count; the LG script reads the same name for
# its machine count and scales the LG app to it on deploy (T7g shrank it
# from 9 to 3).
( env NODES="${LG_NODES:-9}" SKIP_DEPLOY="${LG_SKIP_DEPLOY:-1}" SUB_LGS="${SUB_LGS:-1}" \
    PUB_VUS_TOTAL=$PUB_VUS_TOTAL VEHICLE_POOL=$PUB_VUS_TOTAL PUB_INTERVAL_MS=$PUB_INTERVAL_MS \
    SUB_VUS_TOTAL=$SUB_VUS_TOTAL SUBS_PER_USER=$SUBS_PER_USER \
    RAMP=60s HOLD=$(( SUB_DELAY_SECS + ${SUB_RAMP%s} + ${SUB_HOLD%s} ))s \
    SESSION_MS=900000 SUB_SESSION_MS=900000 \
    SUB_DELAY_SECS=$SUB_DELAY_SECS SUB_RAMP=$SUB_RAMP SUB_HOLD=$SUB_HOLD \
    "$FS/run-fleet-lg.sh" ) >| "$LOG" 2>&1 &
LG=$!
until grep -q "waiting for all LGs to finish" "$LOG" 2>/dev/null; do
    kill -0 $LG 2>/dev/null || { say "LG script exited early"; cat "$LOG"; exit 3; }
    sleep 5
done
say "load running; subscribers start in ${SUB_DELAY_SECS}s"
sleep $(( SUB_DELAY_SECS + RESTART_AT ))

# RESTART_MODE=none is the control: the same load with no restart.
if [ "$RESTART_MODE" = "none" ]; then
    say "CONTROL: no restart epoch_ms=$(( $(date +%s) * 1000 ))"
else
    restart_victim
fi

wait $LG
say "load finished"
mkdir -p "$OUT/${RUN}_k6"; cp -f "$OUT"/*.txt "$OUT/${RUN}_k6/"
fetch_samples "${ALL[@]}"
for M in "${ALL[@]}"; do
    sh_on "$M" "base64 -w0 /tmp/gate_samples.log" | base64 -d >| "$OUT/${RUN}_gate_$M.log"
    say "gate samples $M: $(wc -l < "$OUT/${RUN}_gate_$M.log" | tr -d ' ') rows"
done
say "tripwires (post)"
"$FS/check-tripwires.sh"; say "tripwires post exit=$?"
