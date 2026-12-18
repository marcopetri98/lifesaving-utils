#!/usr/bin/env bash
# Read-only: how soon can a `preemptable` GPU job start on each node, pinned at
# the node's own tier (never borrowing), and what would it preempt?
#
# Policy: try caladan -> magrathea -> akira -> arrakis and take the first node
# that can start the job within 5 minutes. Pin the node's model and declare
# vram at the node's lower bound (or the real need if higher), so no other
# preemptable job can preempt it.
#
# Rules this script models (efficient_policy_v.2.0, checked 2026-12-17):
#   - QoS on `preemptable` = VRAM tier: preemptable_22g/_24g/_47g/_95g.
#     Unpinned (--gres=gpu:N): tier = smallest tier covering the vram
#     declaration; the job may run on that tier's node or borrow a larger one.
#     Pinned (--gres=gpu:<model>:N): tier = the model's tier, whatever vram says.
#   - A preemptable_<T> job preempts only jobs of LOWER tiers, and only after
#     they have run 3 h (PreemptExemptTime). CPU-only jobs on `preemptable` are
#     preemptable_22g. Same-tier jobs never preempt each other.
#   - debug / not_preemptable / cpu_only jobs are never preempted, and their
#     RAM and CPUs are never freed for you.
#   - A job needs idle GPUs AND idle CPUs AND unallocated RAM on ONE node.
#     RAM is often the scarce resource (cpu_only jobs hold it).
#
# Usage: preemptable_availability.sh [-g GPUS] [-m MEM] [-c CPUS] [-v VRAM]
#   -g  GPUs per job                  (default 1)
#   -m  host RAM per job, like --mem  (default 16G; 32G, 16000M)
#   -c  CPUs per job                  (default 4)
#   -v  real peak VRAM per GPU        (default 1G; decides the lowest tier)
# From another machine: ssh <host> 'bash -s' -- -g 1 -m 32G < preemptable_availability.sh
set -uo pipefail

gpus=1; mem=16G; cpus=4; vram=1G
while getopts "g:m:c:v:" opt; do
    case "$opt" in
        g) gpus="$OPTARG" ;; m) mem="$OPTARG" ;; c) cpus="$OPTARG" ;; v) vram="$OPTARG" ;;
        *) echo "usage: $0 [-g GPUS] [-m MEM] [-c CPUS] [-v VRAM]" >&2; exit 2 ;;
    esac
done
to_mb() { case "$1" in *G) echo $(( ${1%G} * 1024 )) ;; *M) echo "${1%M}" ;; *) echo "$1" ;; esac; }
for v in "$gpus" "$cpus"; do [[ "$v" =~ ^[0-9]+$ ]] || { echo "bad number: $v" >&2; exit 2; }; done
for v in "$mem" "$vram"; do [[ "$v" =~ ^[0-9]+[GM]?$ ]] || { echo "bad size: $v (use 32G or 16000M)" >&2; exit 2; }; done
mem_mb="$(to_mb "$mem")"; vram_mb="$(to_mb "$vram")"
me="$(id -un)"

echo "== 0. Policy state =="
if [[ -e /etc/slurm/efficient_policy.preemptable_only ]]; then
    echo "not_preemptable: CLOSED (new jobs are rejected; only preemptable, debug, cpu_only accept work)"
else
    echo "not_preemptable: open (1 day, max 3 GPUs per user)"
fi
reasons="$(sinfo -R -h -o '%n|%E|%H' 2>/dev/null)"
if [[ -n "$reasons" ]]; then
    echo "drained/down nodes:"; echo "$reasons" | sed 's/^/  /'
else
    echo "drained/down nodes: none"
fi
myfs="$(sshare -n -P -o User,FairShare -u "$me" 2>/dev/null | awk -F'|' -v me="$me" '$1 == me { print $2; exit }')"
myfs="${myfs:-0}"
myprio="$(awk -v f="$myfs" 'BEGIN { printf "%d", 100000 * 1000 / 3000 + 10000 * f }')"
echo "request: ${gpus} GPU(s), ${cpus} CPUs, ${mem} RAM, real VRAM ${vram} per GPU"
echo "my FairShare=${myfs}: a new preemptable job of mine starts at priority ~${myprio} (+~714 per day of waiting)"

{
    sinfo -N -h -p preemptable -O "NodeList:|,StateLong:|,CPUsState:|,Memory:|,AllocMem:|,Gres:|,GresUsed:|" | sed 's/^/N|/'
    squeue -a -h -t R -O "JobArrayID:|,Partition:|,QOS:|,UserName:|,TimeUsed:|,NodeList:|,tres-alloc:|" | sed 's/^/R|/'
    squeue -a -h -t PD -O "JobArrayID:|,Partition:|,QOS:|,UserName:|,PriorityLong:|,Reason:|,tres-per-node:|,Feature:|,StartTime:|" | sed 's/^/P|/'
} | awk -F'|' -v G="$gpus" -v C="$cpus" -v M="$mem_mb" -v V="$vram_mb" -v me="$me" -v myprio="$myprio" '
function secs(t,   d, p, n) {
    d = 0
    if (t ~ /-/) { split(t, p, "-"); d = p[1]; t = p[2] }
    n = split(t, p, ":")
    return d * 86400 + (n == 3 ? p[1] * 3600 + p[2] * 60 + p[3] : p[1] * 60 + p[2])
}
function mb(s,   n, u) {
    n = s + 0; u = substr(s, length(s), 1)
    return (u == "T") ? n * 1048576 : (u == "G") ? n * 1024 : n
}
function tres(s, key,   a, i, n) {
    n = split(s, a, ",")
    for (i = 1; i <= n; i++) if (index(a[i], key "=") == 1) return substr(a[i], length(key) + 2)
    return 0
}
function qtier(q) {
    if (match(q, /(preemptable|bulk)_(22|24|47|95)g$/)) return tidx[substr(q, RSTART + RLENGTH - 3, 3)]
    return 0
}
function hm(s) { return sprintf("%dh%02dm", int(s / 3600), int((s % 3600) / 60)) }
BEGIN {
    split("22g 24g 47g 95g", tn, " ")
    for (i = 1; i <= 4; i++) tidx[tn[i]] = i
    cap[1] = 23034; cap[2] = 24576; cap[3] = 49140; cap[4] = 97887
    lb[1] = 1; lb[2] = 23035; lb[3] = 24577; lb[4] = 49141
    decl[1] = ""; decl[2] = "23G"; decl[3] = "25G"; decl[4] = "48G"
    mt["l4"] = 1; mt["quadro_rtx_6000"] = 2; mt["nvidia_rtx_a6000"] = 3; mt["rtx_pro_6000"] = 4
    gcost[1] = 20; gcost[2] = 20; gcost[3] = 28; gcost[4] = 48
    need = 0; for (i = 4; i >= 1; i--) if (V <= cap[i]) need = i
}
$1 == "N" {
    n = $2; nodes[++nn] = n
    g = $7; sub(/\(.*/, "", g); k = split(g, p, ":"); model[n] = p[2]; tot[n] = p[k] + 0
    u = $8; sub(/\(.*/, "", u); k = split(u, q, ":"); used = q[k] + 0
    split($4, c, "/")
    ok[n] = ($3 ~ /^(idle|mixed|allocated|completing)/ && $3 !~ /(drain|down|maint|fail|reserved)/)
    st[n] = $3
    ntier[n] = mt[model[n]] + 0
    ig[n] = ok[n] ? tot[n] - used : 0; ic[n] = c[2] + 0; im[n] = $5 - $6
    next
}
$1 == "R" {
    t = qtier($4); if (t == 0) next
    n = $7; j = ++nv[n]
    vid[n, j] = $2; vu[n, j] = $5; vt[n, j] = t; vq[n, j] = $4
    vel[n, j] = secs($6); vg[n, j] = tres($8, "gres/gpu") + 0
    vc[n, j] = tres($8, "cpu") + 0; vm[n, j] = mb(tres($8, "mem"))
    next
}
$1 == "P" {
    if ($8 !~ /gpu/) next
    r = $7
    if (r ~ /Dependency|Held|Hold|QOSMax|QOSGrp|AssocMax|AssocGrp|ArrayTaskLimit|BeginTime/) next
    pi = ++np
    pid[pi] = $2; ppart[pi] = $3; pq[pi] = $4; pu[pi] = $5; pp[pi] = $6 + 0; pr[pi] = r; pst[pi] = $10
    g = $8; sub(/^gres\//, "", g); k = split(g, a, ":")
    pmodel[pi] = (k >= 3) ? a[2] : ""
    pfeat[pi] = $9
    pahead[pi] = ($3 != "preemptable") || ($6 + 0 > myprio) || ($5 == me)
    next
}
# can pending job i use node n?
function usable(i, n,   f, t) {
    if (pmodel[i] != "") return pmodel[i] == model[n]
    f = pfeat[i]
    if (f ~ /^exact_/) return tidx[substr(f, 7)] == ntier[n]
    if (f ~ /^min_/)   return tidx[substr(f, 5)] <= ntier[n]
    return 1
}
END {
    print ""
    print "== 1. Nodes: free resources now (a job needs GPUs, CPUs and RAM on one node) =="
    for (i = 1; i <= nn; i++) {
        n = nodes[i]
        fit = (ig[n] >= G && ic[n] >= C && im[n] >= M)
        why = ""
        if (!ok[n]) why = " not schedulable (" st[n] ")"
        else if (!fit) why = " short of:" (ig[n] < G ? " gpus" : "") (ic[n] < C ? " cpus" : "") (im[n] < M ? " ram" : "")
        printf "%-10s %-17s tier=%-3s gpus idle=%d/%d  cpus idle=%-4d  ram free=%dG  fits now: %s%s\n",
            n, model[n], tn[ntier[n]], ig[n], tot[n], ic[n], im[n] / 1024, fit ? "yes" : "no", why
    }

    print ""
    print "== 2. Running preemptable jobs per node (victim tier, run time, preemptable now?) =="
    for (i = 1; i <= nn; i++) {
        n = nodes[i]
        for (j = 1; j <= nv[n]; j++)
            printf "%-10s %-14s %-12s %-16s run=%-8s gpus=%d cpus=%-3d ram=%dG  %s  %s\n", n, vid[n, j], vu[n, j], vq[n, j],
                hm(vel[n, j]), vg[n, j], vc[n, j], vm[n, j] / 1024,
                (vel[n, j] >= 10800 ? "past 3h" : "exempt " hm(10800 - vel[n, j]) " more"),
                (vg[n, j] == 0 ? "(cpu-only)" : (ntier[n] > vt[n, j] ? "(borrowing)" : ""))
    }

    print ""
    print "== 3. Pending GPU jobs that may start before mine (other queues, higher priority, or mine) =="
    for (i = 1; i <= np; i++) if (pahead[i])
        printf "%-16s %-15s %-16s %-12s prio=%-6d %-10s est=%s on: %s\n", pid[i], ppart[i], pq[i], pu[i], pp[i], pr[i], pst[i],
            (pmodel[i] != "" ? pmodel[i] : (pfeat[i] != "(null)" ? pfeat[i] : "any"))

    print ""
    print "== 4. Options, pinned at the own tier of each node (sorted: start in 5-min steps, then caladan > magrathea > akira > arrakis, victims, cost) =="
    if (need == 0) { print "VRAM above 95G fits no GPU"; exit }
    for (i = 1; i <= nn; i++) {
        n = nodes[i]; nt = ntier[n]
        if (!ok[n] || nt < need) continue
        t = nt
        {
            # resources missing now
            dg = G - ig[n]; dc = C - ic[n]; dm = M - im[n]
            # candidate victims: lower tier than t, sorted by remaining exemption
            nc = 0
            for (j = 1; j <= nv[n]; j++) if (vt[n, j] < t) {
                rem = 10800 - vel[n, j]; if (rem < 0) rem = 0
                for (k = ++nc; k > 1 && crem[k - 1] > rem; k--) { crem[k] = crem[k - 1]; cj[k] = cj[k - 1] }
                crem[k] = rem; cj[k] = j
            }
            wait = 0; ids = ""; nvic = 0; cpuv = 0
            for (k = 1; k <= nc && (dg > 0 || dc > 0 || dm > 0); k++) {
                j = cj[k]
                if (!((dg > 0 && vg[n, j] > 0) || (dc > 0 && vc[n, j] > 0) || (dm > 0 && vm[n, j] > 0))) continue
                dg -= vg[n, j]; dc -= vc[n, j]; dm -= vm[n, j]
                if (crem[k] > wait) wait = crem[k]
                if (vg[n, j] == 0) cpuv = 1
                ids = ids (nvic++ ? "," : "") vid[n, j]
            }
            if (dg > 0 || dc > 0 || dm > 0) { when = "never (even preempting every lower-tier job)"; wkey = 999999 }
            else if (nvic == 0)             { when = "now, idle resources"; wkey = 0 }
            else if (wait == 0)             { when = "now, preempting " nvic ": " ids; wkey = 0 }
            else                            { when = "in ~" hm(wait) ", preempting " nvic ": " ids; wkey = wait }
            if (cpuv && wkey < 999999) when = when " [includes a cpu-only job, preempted to free its RAM/CPUs]"
            ahead = 0
            for (q2 = 1; q2 <= np; q2++) if (pahead[q2] && usable(q2, n)) ahead++
            vd = (V >= lb[t]) ? (V % 1024 == 0 ? (V / 1024) "G" : V "M") : decl[t]
            if (vd == "") vd = (V % 1024 == 0 ? (V / 1024) "G" : V "M")
            how = "--partition=preemptable --gres=gpu:" model[n] ":" G " --comment=vram=" vd
            land = "own tier: only debug/not_preemptable can preempt it"
            cost = G * gcost[nt] + C * 0.32
            printf "%06d|%d|%03d|%07.2f|tier=%-3s node=%-10s start: %s\n    submit: %s\n    landing: %s; cost %.1f/h; pending jobs ahead that can use this node: %d\n",
                int((wkey + 299) / 300), t, nvic, cost, tn[t], n, when, how, land, cost, ahead
        }
    }
}' > "${TMPDIR:-/tmp}/pa.$$"

# Print sections 0-3 as they are, then section 4 sorted by its key.
awk '/^[0-9]{6}\|/ { exit } { print }' "${TMPDIR:-/tmp}/pa.$$"
awk '/^[0-9]{6}\|/ { if (rec != "") print rec; rec = $0; next } rec != "" { rec = rec "\x01" $0 } END { if (rec != "") print rec }' "${TMPDIR:-/tmp}/pa.$$" \
    | sort -t'|' -k1,1n -k2,2n -k3,3n -k4,4n | cut -d'|' -f5- | tr '\001' '\n'
rm -f "${TMPDIR:-/tmp}/pa.$$"

echo
echo "Notes: CPU-only preemptable jobs (QoS preemptable_22g) are preempted too, to free RAM/CPUs (seen in slurm_jobcomp.log)."
echo "sbatch --test-only start times are unreliable when preemption is involved; a 'Preempts:' line means 'likely now'."
