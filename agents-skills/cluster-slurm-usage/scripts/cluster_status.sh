#!/usr/bin/env bash
# Read-only snapshot of cluster load and of the current user's standing.
# Arguments are passed to preemptable_availability.sh to size the request:
#   cluster_status.sh [-g GPUS] [-m MEM] [-c CPUS] [-v VRAM]
set -uo pipefail

me="$(id -un)"
partitions="debug,not_preemptable,cpu_only,preemptable"
here="$(dirname "$0")"

echo "== Partitions: availability, max time (%l), default time (%L), nodes, GPUs =="
sinfo -p "$partitions" -o "%16P %6a %12l %12L %6D %G"

echo
echo "== Queue depth (running / pending jobs) =="
for p in ${partitions//,/ }; do
    running="$(squeue -h -p "$p" -t R 2>/dev/null | wc -l)"
    pending="$(squeue -h -p "$p" -t PD 2>/dev/null | wc -l)"
    printf '%-16s running=%-5s pending=%s\n' "$p" "$running" "$pending"
done

echo
echo "== Preemption settings =="
scontrol show config 2>/dev/null | grep -E '^(PreemptType|PreemptMode|PreemptParameters|PriorityWeight(QOS|FairShare|Age)) ' | tr -s ' '
sacctmgr -n -P show qos format=Name,Priority,MaxTRESPU,MaxJobsPU,PreemptMode,PreemptExemptTime,GraceTime 2>/dev/null \
    | awk -F'|' 'function d(x) { return x == "" ? "-" : x }
        $1 ~ /^(debug|not_preemptable|cpu_only|preemptable_)/ {
            printf "qos %-16s prio=%-5s per-user=%-14s jobs=%-3s mode=%-15s exempt=%-9s grace=%s\n", $1, d($2), d($3), d($4), d($5), d($6), d($7) }'

echo
echo "== Where can a preemptable job start, and what would it preempt? =="
bash "$here/preemptable_availability.sh" "$@" || echo "(could not check preemptable availability)"

echo
echo "== My fair share compared with the other users =="
bash "$here/fairshare_rank.sh" || echo "(could not rank fair share)"

echo
echo "== My jobs =="
squeue -u "$me" -o "%.14i %.16P %.16q %.24j %.2t %.11M %.11l %.24b %.10k %R"
