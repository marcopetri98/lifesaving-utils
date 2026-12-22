#!/usr/bin/env bash
# Read-only: how soon can a `preemptable` GPU job start on each node it may use,
# pinned at the node's own tier (never borrowing), and what would it preempt?
#
# Node policy (see SKILL.md, "The goal"):
#   real VRAM <= 22G  -> caladan or magrathea, whichever starts sooner
#   23G - 24G         -> magrathea
#   25G - 47G         -> akira
#   48G - 95G         -> arrakis
#   -n NODE forces one node when the job needs that hardware.
# Larger nodes are shown only for information, never as options.
#
# Rules modelled (live config checked 2026-12-22, Slurm 25.11):
#   - QoS on `preemptable` = VRAM tier: preemptable_22g/_24g/_47g/_95g. Pinned
#     (--gres=gpu:<model>:N) jobs get the model's tier.
#   - PreemptMode=PRIORITY,REQUEUE plus QoS PreemptMode=within: a pending job may
#     preempt a running job past its first 3 h (PreemptExemptTime) if the
#     victim's QoS is a lower tier, or the SAME tier and the victim's priority is
#     lower than the pending job's. Priority = W_QOS * QoSprio / maxQoSprio
#     + W_FS * FairShare (age weight is 0). A running job keeps the priority it
#     had when it started.
#   - GraceTime=5 min: a victim gets SIGTERM and is killed and requeued 5 min
#     later, so a start that needs preemption takes at least ~5 min.
#   - debug / not_preemptable / cpu_only jobs are never preempted.
#   - A job needs idle GPUs AND idle CPUs AND unallocated RAM on ONE node, and
#     pending cpu_only jobs (higher partition tier) get freed CPUs/RAM first.
#
# Usage: preemptable_availability.sh [-g GPUS] [-m MEM] [-c CPUS] [-v VRAM] [-n NODE]
#   -g  GPUs per job                  (default 1)
#   -m  host RAM per job, like --mem  (default 16G; 32G, 16000M)
#   -c  CPUs per job                  (default 4)
#   -v  real peak VRAM per GPU        (default 1G)
#   -n  only this node (job requires that hardware)
# From another machine: ssh <host> 'bash -s' -- -g 1 -m 32G -v 20G < preemptable_availability.sh
set -uo pipefail

gpus=1; mem=16G; cpus=4; vram=1G; only=""
while getopts "g:m:c:v:n:" opt; do
    case "$opt" in
        g) gpus="$OPTARG" ;; m) mem="$OPTARG" ;; c) cpus="$OPTARG" ;; v) vram="$OPTARG" ;; n) only="$OPTARG" ;;
        *) echo "usage: $0 [-g GPUS] [-m MEM] [-c CPUS] [-v VRAM] [-n NODE]" >&2; exit 2 ;;
    esac
done
to_mb() { case "$1" in *G) echo $(( ${1%G} * 1024 )) ;; *M) echo "${1%M}" ;; *) echo "$1" ;; esac; }
for v in "$gpus" "$cpus"; do [[ "$v" =~ ^[0-9]+$ ]] || { echo "bad number: $v" >&2; exit 2; }; done
for v in "$mem" "$vram"; do [[ "$v" =~ ^[0-9]+[GM]?$ ]] || { echo "bad size: $v (use 32G or 16000M)" >&2; exit 2; }; done
mem_mb="$(to_mb "$mem")"; vram_mb="$(to_mb "$vram")"
me="$(id -un)"
tmp="${TMPDIR:-/tmp}/pa.$$"
trap 'rm -f "$tmp" "$tmp.fs"' EXIT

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
echo "request: ${gpus} GPU(s), ${cpus} CPUs, ${mem} RAM, real VRAM ${vram} per GPU${only:+, only on $only}"

# Live weights and QoS priorities.
cfg="$(scontrol show config 2>/dev/null)"
wq="$(awk '$1 == "PriorityWeightQOS" { print $3 }' <<< "$cfg")"; wq="${wq:-100000}"
wf="$(awk '$1 == "PriorityWeightFairShare" { print $3 }' <<< "$cfg")"; wf="${wf:-10000}"
qos="$(sacctmgr -n -P show qos format=Name,Priority 2>/dev/null | paste -sd';' -)"
sshare -a -n -P -o User,FairShare 2>/dev/null | awk -F'|' '$1 != ""' > "$tmp.fs"
myfs="$(awk -F'|' -v me="$me" '$1 == me { print $2; exit }' "$tmp.fs")"; myfs="${myfs:-0}"
active="$(squeue -h -o '%u' 2>/dev/null | sort -u | paste -sd' ' -)"
awk -F'|' -v me="$me" -v myfs="$myfs" -v active=" $active " '
    $1 != me && !seen[$1]++ { n++; if ($2 + 0 > myfs + 0) { better++; if (index(active, " " $1 " ")) abetter++ } }
    END { printf "my FairShare=%s: %d of %d other users rank better (%d of them have jobs queued or running);\n", myfs, better, n, abetter
          print "  any of them can preempt a same-tier job of mine after its first 3 h" }' "$tmp.fs"

{
    sinfo -N -h -p preemptable -O "NodeList:|,StateLong:|,CPUsState:|,Memory:|,AllocMem:|,Gres:|,GresUsed:|" | sed 's/^/N|/'
    squeue -a -h -t R -O "JobArrayID:|,Partition:|,QOS:|,UserName:|,TimeUsed:|,TimeLeft:|,NodeList:|,PriorityLong:|,tres-alloc:|" | sed 's/^/R|/'
    squeue -a -h -t PD -O "JobArrayID:|,Partition:|,QOS:|,UserName:|,PriorityLong:|,Reason:|,tres-per-node:|,Feature:|,StartTime:|" | sed 's/^/P|/'
} | awk -F'|' -v G="$gpus" -v C="$cpus" -v M="$mem_mb" -v V="$vram_mb" -v me="$me" -v only="$only" \
        -v wq="$wq" -v wf="$wf" -v myfs="$myfs" -v qos="$qos" '
function secs(t,   d, p, n) {
    if (t ~ /UNLIMITED|INVALID|NOT_SET/) return 1e9
    d = 0
    if (t ~ /-/) { split(t, p, "-"); d = p[1]; t = p[2] }
    n = split(t, p, ":")
    return d * 86400 + (n == 3 ? p[1] * 3600 + p[2] * 60 + p[3] : n == 2 ? p[1] * 60 + p[2] : p[1])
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
function vstr(v) { return (v % 1024 == 0) ? (v / 1024) "G" : v "M" }
BEGIN {
    split("22g 24g 47g 95g", tn, " ")
    for (i = 1; i <= 4; i++) tidx[tn[i]] = i
    cap[1] = 23034; cap[2] = 24576; cap[3] = 49140; cap[4] = 97887
    lbv[1] = 0; lbv[2] = 23552; lbv[3] = 25600; lbv[4] = 49152      # 23G, 25G, 48G
    mt["l4"] = 1; mt["quadro_rtx_6000"] = 2; mt["nvidia_rtx_a6000"] = 3; mt["rtx_pro_6000"] = 4
    gcost[1] = 20; gcost[2] = 20; gcost[3] = 28; gcost[4] = 48
    need = 0; for (i = 4; i >= 1; i--) if (V <= cap[i]) need = i
    # allowed tiers: <=22G -> 22g or 24g; otherwise exactly the needed tier
    for (i = 1; i <= 4; i++) allow[i] = (need == 1) ? (i <= 2) : (i == need)
    nq = split(qos, qa, ";"); qmax = 0
    for (i = 1; i <= nq; i++) { split(qa[i], kv, "|"); qp[kv[1]] = kv[2] + 0; if (kv[2] + 0 > qmax) qmax = kv[2] + 0 }
    for (i = 1; i <= 4; i++) myprio[i] = int(wq * qp["preemptable_" tn[i]] / (qmax ? qmax : 1) + wf * myfs)
    GRACE = 300; EXEMPT = 10800; LONG = 7200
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
    n = $8; j = ++na[n]
    aid[n, j] = $2; apart[n, j] = $3; au[n, j] = $5; aq[n, j] = $4
    ael[n, j] = secs($6); aleft[n, j] = secs($7); apr[n, j] = $9 + 0
    ag[n, j] = tres($10, "gres/gpu") + 0; ac[n, j] = tres($10, "cpu") + 0; am[n, j] = mb(tres($10, "mem"))
    at[n, j] = qtier($4)
    next
}
$1 == "P" {
    r = $7
    if (r ~ /Dependency|Held|Hold|QOSMax|QOSGrp|AssocMax|AssocGrp|ArrayTaskLimit|BeginTime/) next
    if ($3 == "cpu_only") { cpupend++; next }
    if ($8 !~ /gpu/) next
    pi = ++np
    pid[pi] = $2; ppart[pi] = $3; pq[pi] = $4; pu[pi] = $5; pp[pi] = $6 + 0; pr[pi] = r; pst[pi] = $10
    g = $8; sub(/^gres\//, "", g); k = split(g, a, ":")
    pmodel[pi] = (k >= 3) ? a[2] : ""
    pfeat[pi] = $9
    next
}
function usable(i, n,   f) {
    if (pmodel[i] != "") return pmodel[i] == model[n]
    f = pfeat[i]
    if (f ~ /^exact_/) return tidx[substr(f, 7)] == ntier[n]
    if (f ~ /^min_/)   return tidx[substr(f, 5)] <= ntier[n]
    return 1
}
# can a pinned job of mine on node n (tier nt) preempt running job j there now or later?
function victim(n, j, nt) {
    if (at[n, j] == 0) return 0                            # debug, not_preemptable, cpu_only
    if (at[n, j] < nt) return 1
    return (at[n, j] == nt && apr[n, j] < myprio[nt])
}
function ahead(i, n) {
    if (!usable(i, n)) return 0
    return (ppart[i] != "preemptable") || (pp[i] > myprio[ntier[n]]) || (pu[i] == me)
}
# estimate for node n; sets W (seconds), WHEN (text), NV (victims)
function estimate(n,   nt, dg, dc, dm, nc, j, k, rem, wait, ids, cpuv, eg, ec, em, ne, ew) {
    nt = ntier[n]
    dg = G - ig[n]; dc = C - ic[n]; dm = M - im[n]
    if (dg <= 0 && dc <= 0 && dm <= 0) { W = 0; WHEN = "now, idle resources"; NV = 0; return }
    # (a) by preemption: victims sorted by remaining exemption
    nc = 0
    for (j = 1; j <= na[n]; j++) if (victim(n, j, nt)) {
        rem = EXEMPT - ael[n, j]; if (rem < 0) rem = 0
        for (k = ++nc; k > 1 && crem[k - 1] > rem; k--) { crem[k] = crem[k - 1]; cj[k] = cj[k - 1] }
        crem[k] = rem; cj[k] = j
    }
    wait = 0; ids = ""; NV = 0; cpuv = 0
    for (k = 1; k <= nc && (dg > 0 || dc > 0 || dm > 0); k++) {
        j = cj[k]
        if (!((dg > 0 && ag[n, j] > 0) || (dc > 0 && ac[n, j] > 0) || (dm > 0 && am[n, j] > 0))) continue
        dg -= ag[n, j]; dc -= ac[n, j]; dm -= am[n, j]
        if (crem[k] > wait) wait = crem[k]
        if (ag[n, j] == 0) cpuv = 1
        ids = ids (NV++ ? "," : "") aid[n, j] "(" au[n, j] "," (at[n, j] == nt ? "same tier" : "lower tier") ")"
    }
    pw = (dg > 0 || dc > 0 || dm > 0) ? 1e9 : wait + GRACE
    # (b) by running jobs reaching their time limits (an upper bound: they may end sooner)
    eg = G - ig[n]; ec = C - ic[n]; em = M - im[n]; ne = 0
    for (j = 1; j <= na[n]; j++) {
        for (k = ++ne; k > 1 && eleft[k - 1] > aleft[n, j]; k--) { eleft[k] = eleft[k - 1]; ej[k] = ej[k - 1] }
        eleft[k] = aleft[n, j]; ej[k] = j
    }
    ew = 1e9
    for (k = 1; k <= ne; k++) {
        j = ej[k]; eg -= ag[n, j]; ec -= ac[n, j]; em -= am[n, j]
        if (eg <= 0 && ec <= 0 && em <= 0) { ew = eleft[k]; break }
    }
    if (pw <= ew && pw < 1e9) {
        W = pw
        WHEN = (wait == 0 ? "in ~5-10 min" : "in ~" hm(pw)) " (5-min grace), preempting " NV ": " ids
        if (cpuv) WHEN = WHEN " [includes cpu-only jobs]"
    } else if (ew < 1e9) {
        W = ew; NV = 0
        WHEN = "by ~" hm(ew) " at the latest, when running jobs reach their time limits (" (pw < 1e9 ? "preemption would take ~" hm(pw) ")" : "no preemption possible)")
    } else { W = 1e9; NV = 0; WHEN = "unknown (cannot fit even when all jobs end)" }
}
END {
    printf "my priority per tier: 22g %d, 24g %d, 47g %d, 95g %d\n", myprio[1], myprio[2], myprio[3], myprio[4]
    if (cpupend) printf "pending cpu_only jobs: %d (their partition ranks higher: they take freed CPUs/RAM first)\n", cpupend
    print ""
    print "== 1. Nodes: free resources now (a job needs GPUs, CPUs and RAM on one node) =="
    for (i = 1; i <= nn; i++) {
        n = nodes[i]
        fit = (ig[n] >= G && ic[n] >= C && im[n] >= M)
        why = ""
        if (!ok[n]) why = " not schedulable (" st[n] ")"
        else if (!fit) why = " short of:" (ig[n] < G ? " gpus" : "") (ic[n] < C ? " cpus" : "") (im[n] < M ? " ram" : "")
        printf "%-10s %-17s tier=%-3s gpus idle=%d/%d  cpus idle=%-4d  ram free=%dG  fits now: %s%s\n",
            n, model[n], tn[ntier[n]], ig[n], tot[n], ic[n], im[n] / 1024, (fit ? "yes" : "no"), why
    }

    print ""
    print "== 2. Running preemptable jobs per node (can a pinned job of mine on that node preempt it?) =="
    for (i = 1; i <= nn; i++) {
        n = nodes[i]
        for (j = 1; j <= na[n]; j++) if (at[n, j] > 0)
            printf "%-10s %-14s %-12s %-16s prio=%-6d run=%-8s gpus=%d cpus=%-3d ram=%dG  %s %s\n", n, aid[n, j], au[n, j], aq[n, j],
                apr[n, j], hm(ael[n, j]), ag[n, j], ac[n, j], am[n, j] / 1024,
                (!victim(n, j, ntier[n]) ? "not by me" : (ael[n, j] >= EXEMPT ? "YES now" : "yes in " hm(EXEMPT - ael[n, j]))),
                (ag[n, j] == 0 ? "(cpu-only)" : (ntier[n] > at[n, j] ? "(borrowing)" : ""))
    }

    print ""
    print "== 3. Pending GPU jobs that would be scheduled before mine on some node =="
    for (i = 1; i <= np; i++) {
        isah = 0; for (k = 1; k <= nn; k++) if (ahead(i, nodes[k])) isah = 1
        if (isah) printf "%-16s %-15s %-16s %-12s prio=%-6d %-10s est=%s on: %s\n", pid[i], ppart[i], pq[i], pu[i], pp[i], pr[i], pst[i],
            (pmodel[i] != "" ? pmodel[i] : (pfeat[i] != "(null)" ? pfeat[i] : "any"))
    }

    print ""
    if (need == 0) { print "VRAM above 95G fits no GPU"; exit }
    print "== 4. Options (pinned at the node tier; sorted: start in 5-min steps, then smaller node, victims, cost) =="
    for (i = 1; i <= nn; i++) {
        n = nodes[i]; nt = ntier[n]
        if (!ok[n] || nt < need) continue
        if (only != "" ? n != only : !allow[nt]) { extra[n] = 1; continue }
        estimate(n)
        ah = 0; for (k = 1; k <= np; k++) if (ahead(k, n)) ah++
        vd = (nt == 1) ? vstr(V) : (V > lbv[nt] ? vstr(V) : vstr(lbv[nt]))
        cost = G * gcost[nt] + C * 0.32
        printf "%06d|%d|%03d|%07.2f|%d|node=%-10s tier=%-3s start: %s\n    submit: --partition=preemptable --gres=gpu:%s:%d --comment=vram=%s\n    cost %.1f/h; pending jobs ahead on this node: %d\n",
            int((W + 299) / 300), nt, NV, cost, W, n, tn[nt], WHEN, model[n], G, vd, cost, ah
    }
    for (n in extra) {
        estimate(n)
        printf "X|node=%-10s tier=%-3s start: %s\n", n, tn[ntier[n]], WHEN
    }
}' > "$tmp"

awk '/^[0-9]{6}\|/ || /^X\|/ { exit } { print }' "$tmp"
awk '/^[0-9]{6}\|/ { if (rec != "") print rec; rec = $0; next } /^X\|/ { if (rec != "") print rec; rec = ""; next } rec != "" { rec = rec "\x01" $0 } END { if (rec != "") print rec }' "$tmp" \
    | sort -t'|' -k1,1n -k2,2n -k3,3n -k4,4n > "$tmp.opt"
cut -d'|' -f6- "$tmp.opt" | tr '\001' '\n'
best="$(head -1 "$tmp.opt" | cut -d'|' -f5)"
if [[ -z "$best" ]]; then
    echo "(no node allowed for this request is schedulable)"
elif (( best > 7200 )); then
    echo
    echo "WARNING: the fastest allowed option starts in more than 2 hours (or at an unknown time). Tell the user."
fi
rm -f "$tmp.opt"
if grep -q '^X|' "$tmp"; then
    echo
    echo "== 5. Other nodes, for information only (do not declare them unless the job needs that hardware) =="
    grep '^X|' "$tmp" | cut -d'|' -f2-
fi

echo
echo "Notes: start estimates by time limits are upper bounds; preemption-based starts take >= 5 min (grace) and the"
echo "scheduler may take a few more minutes to trigger them; the freed resources can go to a higher-priority job."
