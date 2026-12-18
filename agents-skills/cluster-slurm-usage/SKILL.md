---
name: cluster-slurm-usage
description: Operate the user's university HPC cluster through SLURM - inspect the queue and partitions, choose a partition and a VRAM declaration, write and submit sbatch jobs, monitor them and cancel the user's own jobs. Use whenever the user mentions the cluster, HPC, SLURM, sbatch, srun, squeue, scancel, GPUs on the cluster, job arrays, partitions (preemptable, not_preemptable, debug, cpu_only, or the old names bulk, normal, cpu), VRAM tiers, idle GPUs, fair share or preemption, or asks to run, schedule, check or stop a job there.
---

# Cluster SLURM Usage

Act as the user's operator on a SLURM cluster. Run SLURM commands, decide on
partitions and resources, and keep the user's jobs healthy, while never
touching anyone else's jobs.

Commands run on a cluster login node. If you are not already on one, run them
over SSH (`ssh <host> '<command>'`). Find the host in this order:

1. the `AGENTS.md` of the repository you are working in, which should name
   the cluster host;
2. otherwise `hpc`, the name the user usually keeps in the computer's hosts
   file or SSH config (`ssh hpc '<command>'`);
3. if that does not resolve or connect, ask the user.

Never run heavy computation on the login node itself: anything beyond
inspecting files or compiling small things goes through `sbatch` or `srun`.

**Sources.** This file was last checked against the live cluster on
2026-12-18 (policy "efficient_policy_v.2.0", Slurm 25.11). The admins describe
the policy at
<https://archettialberto.github.io/airlab_server_guidelines/docs/scheduling/>
and `.../docs/slurm`. The guide is useful but not always precise. Where it,
this file and the live cluster disagree, the live cluster wins (see the last
section).

## How to take instructions

The user can drive you in three ways. Support all of them.

1. **Explicit commands** ("run squeue", "cancel 48213", "submit slurm/train.sbatch.sh"):
   execute them as given, subject only to the safety rules below.
2. **Goals** ("train this model for ~3 days on 2 GPUs"): pick the partition,
   the VRAM declaration, resources and job structure yourself using the
   decision policy below, then state the choice in one or two sentences with
   the reason and submit.
3. **Questions** ("is the cluster busy?", "where is my job?"): answer from live
   command output, never from memory or from this file alone.

Ask a short question instead of guessing only when a missing fact would change
what you submit: the number of GPUs, the expected run time, the command to run,
the peak VRAM when nothing lets you measure or estimate it, or whether the
program can resume from a checkpoint (required for every `preemptable` job
that runs longer than 3 hours, and for chained arrays).

## Safety rules (non-negotiable)

Let `me` be the output of `id -un`.

1. **Only ever cancel, hold, release, requeue, signal or update jobs owned by
   `me`.** Before any `scancel`, `scontrol hold|release|requeue|update` or
   `scancel --signal`, verify ownership with
   `squeue -h -j <jobid> -o '%u' | sort -u` and proceed only if the sole value
   is `me`. Regular users usually cannot cancel other users' jobs anyway, but
   the user may hold coordinator or admin rights, so the check is mandatory.
2. **Every `scancel` call carries `--user="$(id -un)"`** in addition to the
   explicit job IDs, so SLURM itself filters out anything that is not the
   user's. Prefer the bundled helper, which does both checks:
   `bash scripts/scancel_mine.sh <jobid> [<jobid> ...]`
   (accepts `123` and `123_4`; refuses anything else). If the helper is not
   on the cluster, copy it there or reproduce its checks inline.
3. **Never use filter-only cancellation** (`scancel -p`, `--name`, `--state`,
   `-A`, `-w`, `--qos`) without explicit job IDs, and never `scancel` with no
   job ID. Cancelling all of the user's jobs (`scancel --user="$(id -un)"`)
   is allowed only when the user explicitly asks for exactly that.
4. Cancelling is irreversible. When the user named the job IDs, cancel them.
   When you decided on your own that a job should go (e.g. a broken run, or a
   pending job you want to resubmit with another VRAM declaration), list the
   job IDs, names and states and ask before cancelling.
5. Never use `sudo`, never edit SLURM configuration, and never change another
   user's files.

Preempting other users' jobs through the scheduler, by submitting a job whose
tier lets it preempt theirs, is part of the cluster's policy and is not an
action on their jobs. **Do not ask the user before doing it**, also when they
delegated the whole task: submit, then report who was preempted (see
"Reporting").

## Viewing jobs

- All jobs in partitions the user can see: `squeue`
- All jobs, including hidden partitions: `squeue -a`
- A readable format for either:
  `squeue -a -o "%.14i %.15P %.16q %.10u %.2t %.11M %.11l %.24b %.10k %.10m %R"`
  (`%q` the QoS, i.e. the VRAM tier; `%b` the requested GPUs, `%k` the
  `vram` comment, `%m` the RAM, `%R` the pending reason or the node).
- Only the user's jobs: `squeue --me`
- Expected start times of pending jobs: `squeue --me --start` (unreliable,
  see "Monitoring and troubleshooting").
- Finished or failed jobs:
  `sacct -u "$(id -un)" -S now-2days -X -o JobID,JobName%24,Partition,QOS%16,State,ExitCode,Elapsed,Timelimit,AllocTRES%60`
- Details of one job: `scontrol show job <jobid>`
- Priority breakdown of pending jobs: `sprio -l`, `sprio -j <jobid>`
- Nodes taken out of service: `sinfo -R`

Viewing other users' jobs is fine (`sacct -a` and `sshare -a` show everyone)
and is how you judge cluster load; only acting on them is forbidden.

## Partitions

| Partition | GPUs | Max time | Per-user limit | Preempted? | Interactive |
| --- | --- | --- | --- | --- | --- |
| `debug` | at most 1 | 1 hour | 1 GPU, 1 running job, 4 running + pending | never | yes |
| `not_preemptable` | 1–3 | 1 day | 3 GPUs, 3 running jobs | never | no |
| `cpu_only` | none | 5 days | none | never | yes |
| `preemptable` (default) | any number | 5 days | none | after 3 h, see "Preemption" | no |

- Old names are rejected with "Partition 'X' was renamed 'Y'": `normal` is
  now `not_preemptable`, `bulk` (and `bulk_*`) is `preemptable`, `cpu` is
  `cpu_only`. The old partitions still exist, hidden and drained, only for
  old jobs.
- Interactive jobs (`srun --pty`, `salloc`) are accepted only on `debug` and
  `cpu_only`. `preemptable` and `not_preemptable` accept only `sbatch`.
- **`not_preemptable` can be closed.** While the file
  `/etc/slurm/efficient_policy.preemptable_only` exists, every new
  `not_preemptable` job is rejected with "The not_preemptable queue is
  temporarily closed" (it has been closed since 2026-11-26). Check before
  planning one: `test -e /etc/slurm/efficient_policy.preemptable_only && echo closed`.
  When it is closed, say so to the user; the options left are `preemptable`,
  `debug` and `cpu_only`.
- **Time limits: never pass `--time` / `-t`.** Each partition's default time
  is its maximum, so omitting it gives the job the full allowance. If
  `sinfo -o "%P %l %L"` shows a default (`%L`) shorter than the maximum
  (`%l`), tell the user rather than silently adding `--time`. The admins'
  guide recommends a realistic `--time` because short jobs backfill sooner.
  If a pending job seems held back only by a reservation for another job
  (node state with a trailing `-`, i.e. "planned"), you may suggest a shorter
  `--time` to the user, but do not add it without their agreement.

Confirm the table against `sinfo` and
`sacctmgr show qos format=Name,MaxTRESPU,MaxJobsPU,Preempt%60,PreemptExemptTime`
on first use in a session (`scripts/cluster_status.sh` prints both). If the
live values differ, follow them and tell the user.

## The goal: start within minutes, never preemptable by other `preemptable` jobs

The user's policy for GPU jobs on `preemptable`:

- **Start fast:** within about 5 minutes of submission. Waiting longer is
  acceptable only when no node can start the job within 5 minutes.
- **Never borrow.** The job always runs on a GPU of **its own tier**: pin the
  node's model and declare `vram` at the **lower end of that node's range**
  (or the real need, if higher). Then no other `preemptable` job can preempt
  it; only `debug` and `not_preemptable` jobs can (see "Preemption").
- **Lowest node that achieves it.** Try the nodes from the smallest GPU up
  and take the first one that can start the job within 5 minutes, idle or by
  preempting lower-tier jobs:

  | Order | Node | Pin | Declare `vram` |
  | --- | --- | --- | --- |
  | 1 | caladan | `--gres=gpu:l4:N` | the real need (at most 22G) |
  | 2 | magrathea | `--gres=gpu:quadro_rtx_6000:N` | `23G`, or the real need if higher (at most 24G) |
  | 3 | akira | `--gres=gpu:nvidia_rtx_a6000:N` | `25G`, or the real need if higher (at most 47G) |
  | 4 | arrakis | `--gres=gpu:rtx_pro_6000:N` | `48G`, or the real need if higher (at most 95G) |

  Skip nodes whose GPUs are too small for the real need.
- If no node can start it within 5 minutes, take the earliest start, in
  5-minute steps, and among equal steps the earlier node in the order above.
- Among equal options, fewer preempted jobs, then lower fair-share cost.

Act on this without asking: submit the chosen option, including when it
preempts other users' jobs, and report it.

The levers are the partition, the **VRAM declaration** (which sets the tier,
see "Choosing the GPU and the VRAM declaration"), pinning a model, and the
amount of RAM and CPUs requested. RAM is often the scarce resource: a node
can show idle GPUs that no job can use because its RAM is already allocated.

## Decision policy

Apply the first rule that fits.

1. **CPU-only work** → `cpu_only`. (A CPU-only job on `preemptable` gets
   `preemptable_22g` and can be preempted; `cpu_only` never is.) For a shell:
   `srun -p cpu_only --cpus-per-task=4 --mem=8G --pty bash`.
2. **Quick tests, debugging, interactive checks** (1 GPU, under 1 hour) →
   `debug`. It has the highest priority and preempts `preemptable` jobs that
   have run more than 3 hours, so it usually starts first. It still waits for
   GPUs held by `preemptable` jobs in their first 3 hours. Interactive shell:
   `srun -p debug --gres=gpu:1 --comment=vram=16G --mem=16G --cpus-per-gpu=4 --pty bash`
   (adapt sizes as in "Choosing the GPU and the VRAM declaration").
3. **Every other GPU job** → `preemptable`, submitted the way that starts
   it soonest: follow "Starting fast on preemptable". Runs up to 5 days are
   a single job. Longer runs are a chained array (`--array=0-<N-1>%1`,
   N = ceil(days / 5) + 1), see "Job scripts". The program must resume from
   checkpoints, because any task may be requeued after its first 3 hours.
4. **`not_preemptable`** only when all of these hold: the queue is open, the
   run fits in 1 day (or a chained `%1` array of 1-day tasks), it needs at
   most 3 GPUs, and the program cannot checkpoint or the user asks for a run
   that is never interrupted. It costs 25% more fair share per GPU-hour, and
   an unpinned job there runs **only on the smallest model** matching its
   VRAM (it never borrows), so it often starts later than `preemptable`.
   Offer it to the user as the protected option rather than choosing it
   silently.
5. **Program that cannot resume from checkpoints** and `not_preemptable` is
   closed: use `preemptable` as above. Because the job lands on its own
   tier, only `debug` jobs (1 hour, 1 GPU each) can preempt it. Tell the
   user the remaining risk.

All GPUs of a job sit on one node, so the model caps the count: at most 8 L4
or Quadro, 6 A6000 or RTX PRO.

## Choosing the GPU and the VRAM declaration

### What the declaration does

Every GPU job carries `--comment=vram=<size>`: the peak VRAM per GPU. On
`preemptable` the job submission script turns it, together with `--gres`,
into a **tier** and a QoS:

| Tier / QoS | Model (`--gres` name) | Node | GPUs | Capacity per GPU | Unpinned `vram` range |
| --- | --- | --- | --- | --- | --- |
| `preemptable_22g` | `l4` | caladan | 8 | 23034M | up to 23034M (≤ 22G) |
| `preemptable_24g` | `quadro_rtx_6000` | magrathea | 8 | 24576M | 23035M – 24576M (23G – 24G) |
| `preemptable_47g` | `nvidia_rtx_a6000` | akira | 6 | 49140M | 24577M – 49140M (25G – 47G) |
| `preemptable_95g` | `rtx_pro_6000` | arrakis | 6 | 97887M | 49141M – 97887M (48G – 95G) |

- **Unpinned** (`--gres=gpu:N`): tier = smallest tier whose capacity covers
  `vram`. The job may run on that tier's node **or borrow any larger GPU**.
- **Pinned** (`--gres=gpu:<model>:N`): tier = **the model's tier, whatever the
  `vram` value**; `vram` only has to be at most the model's capacity. The job
  runs only on that node.
- On `not_preemptable` an unpinned job runs only on its own tier's model.
- `--nodelist` must name exactly one of the four nodes and pins like `--gres`.
  `--constraint` and `--prefer` are rejected.

The tier decides **where the job may run** and **whom it may preempt**: a
higher tier can preempt lower-tier jobs (see "Preemption"). Raising the
declaration therefore buys preemption power, at the price of giving up the
smaller models. It does not change the bill: billing follows the GPU
actually allocated, not the declaration.

### How to choose

1. **Estimate the peak VRAM** per GPU. Use, in order of reliability: the
   peak from an earlier run of the same job (logs,
   `torch.cuda.max_memory_allocated()`, `nvidia-smi` output), a short `debug`
   run that measures it, or an estimate from model size, batch size and
   precision. Add a safety margin of about 10–15%. This gives the **lowest
   tier** the job can use. (`sacct` does not keep the comment, so read the
   `vram` of a past job from your notes or logs, or from `squeue -o %k` while
   it is still alive.)
2. **Pick the node** in the order caladan → magrathea → akira → arrakis
   (only nodes whose GPUs can hold the real peak), taking the first that can
   start the job within 5 minutes; see "The goal" and "Starting fast on
   preemptable".
   Example: the job needs 20G. If caladan can start it now, submit
   `--gres=gpu:l4:1 --comment=vram=20G`. If caladan has no free GPU or RAM
   but magrathea can start it now by preempting a 22g job that has run for
   more than 3 hours on a Quadro, submit
   `--gres=gpu:quadro_rtx_6000:1 --comment=vram=23G`. Only if magrathea
   cannot either, try akira with `vram=25G`, then arrakis with `vram=48G`.
3. **Always pin, never borrow.** Submit with `--gres=gpu:<model>:N` and the
   `vram` from the table in "The goal". Pinning sets the tier to the node's
   own, so the job never lands on a borrowed GPU that a higher tier could
   reclaim after 3 hours, and the `vram` at the node's lower end keeps the
   declaration consistent with that tier. Do not submit unpinned
   `--gres=gpu:N` on `preemptable`: Slurm could place it on a larger GPU as
   a borrower.
4. **Never declare more than one GPU offers** (`vram` above 95G is rejected)
   and write whole numbers in `G` or `M`, where 1G = 1024M: `vram=1536M`,
   never `vram=1.5G`. Near a boundary, write it in `M`.

## Starting fast on preemptable

1. **Snapshot.** Run
   `bash scripts/preemptable_availability.sh -g <GPUs> -m <RAM> -c <CPUs> -v <peak VRAM>`
   (also part of `scripts/cluster_status.sh`, which passes its arguments
   on). It is self-contained, so from another machine it runs as
   `ssh <host> 'bash -s' -- -g 1 -m 32G -c 8 -v 20G < scripts/preemptable_availability.sh`.
   It prints:
   - whether `not_preemptable` is closed, drained nodes, and the priority a
     new job of the user would get;
   - per node: idle GPUs, idle CPUs and **unallocated RAM**, and whether the
     request fits now;
   - every running `preemptable` job per node with its tier, run time and
     whether it is past its 3-hour exemption (`borrowing` and `cpu-only`
     are marked);
   - pending GPU jobs that would be scheduled before the user's;
   - **the options**, one per node that can hold the real VRAM, always
     pinned at the node's own tier, sorted as in "The goal" (start time in
     5-minute steps, then node order caladan → arrakis, then victims, then
     cost): when the job could start (now on idle resources, now by
     preempting named jobs, in ~Xh when enough victims pass 3 hours, or
     never), the exact `--gres` and `--comment=vram` to submit, and its cost
     per hour.
2. **Pick** the first option. Do not ask the user, also when the option
   preempts other users' jobs. Note its victim list for the report. If it
   is not caladan, say in the report why the smaller nodes could not start
   the job within 5 minutes (e.g. "caladan: 2G RAM free").
3. **Fit RAM and CPUs.** If the only thing missing is RAM, try a smaller
   `--mem`: the measured peak (`sacct -j <id> -o MaxRSS`) plus 10–15%, and
   rerun the snapshot with it. On caladan RAM is about 22.9G per GPU and on
   magrathea about 31G per GPU, so 48G per GPU there strands GPUs.
4. **Confirm** with a dry run, which submits nothing but passes the
   submission checks:
   `sbatch --test-only -p preemptable --gres=gpu:<model>:N --comment=vram=<size> --mem=<mem> --cpus-per-gpu=<c> --wrap=true`.
   A start time within a minute or so means it starts now. A `Preempts:`
   line means "likely to start now", whatever start time is printed: the
   predicted times are unreliable when preemption is involved.
5. **Submit right away** (the snapshot ages within minutes) and check after
   a minute that the job is `R` with `squeue --me`. If it is still pending,
   look at `scontrol show job <id>` and rerun the snapshot.
6. **Find who was actually preempted.** Once the job runs, read its start
   time and node (`squeue --me -o "%i %S %N"`) and list the jobs preempted
   on that node around then:
   `grep "JobState=PREEMPTED" /var/log/slurm/slurm_jobcomp.log | grep "NodeList=<node>" | tail`
   (each line has `JobId`, `UserId`, `QOS` and `EndTime`; an `EndTime`
   within a minute before your start means your job preempted it). Cross-check
   with the victims the snapshot named:
   `sacct -D -X -j <id1>,<id2> -o JobID,User,QOS,State,End` (`PREEMPTED`
   state; `sacct -s PR` does not work here, filter the State column).
   Report those jobs; if none shows up, say the job started without
   preempting anyone.
7. **Resubmitting.** If a pending job of the user's would start much sooner
   with another tier, pin or RAM, `scontrol update` cannot change it
   (rejected by policy): propose to cancel and resubmit, following safety
   rule 4.

## Preemption

- `PreemptType=preempt/qos`, `PreemptMode=REQUEUE`: a preempted job is
  requeued and **restarts from the first line of its script**. Job scripts
  must therefore be safe to run again and resume from checkpoints.
- `debug` and `not_preemptable` jobs preempt any `preemptable` job.
- A `preemptable_<tier>` job preempts only **lower tiers**:
  `24g` → `22g`; `47g` → `22g`, `24g`; `95g` → `22g`, `24g`, `47g`.
  `preemptable_22g` preempts nobody, and jobs of the same tier never preempt
  each other. A preemptor only takes what it needs on the node it starts
  on, so in practice the victims are lower-tier jobs borrowing that node's
  GPUs, plus lower-tier jobs holding RAM or CPUs it needs.
- **No `preemptable` job can be preempted in its first 3 hours**
  (`PreemptExemptTime=03:00:00`), not even by `debug`.
- Consequences:
  - A job on a GPU of **its own tier** cannot be preempted by any other
    `preemptable` job (nobody has a higher tier for that GPU). Only `debug`
    and `not_preemptable` jobs can preempt it; while `not_preemptable` is
    closed, that leaves `debug` jobs only.
  - A job **borrowing** a larger GPU can be preempted after 3 hours by any
    higher-tier job that needs that GPU.
  - CPU-only jobs on `preemptable` are `preemptable_22g`: any higher tier
    may preempt them to free RAM or CPUs, and does (CPU-only
    `preemptable_22g` jobs appear as `PREEMPTED` in the job log on
    2026-12-18).
- **Fair share plays no role in preemption.** It only orders pending jobs.
- Observed on 2026-12-17: job 40900 (`quadro_rtx_6000`, `vram=23G`, QoS
  `preemptable_24g`) started 49 seconds after submission by preempting a
  `preemptable_22g` job that had borrowed a Quadro and run for 4.5 hours.
- `--requeue` is forced on `preemptable` and `--no-requeue` is rejected.
  Use `--mail-type` with `REQUEUE` to be told.

## Judging fair share

Fair share decides only the order of pending jobs within a queue. It does not
help a job start on busy GPUs and plays no role in preemption, so it matters
much less than the tier.

- Priority = 100000 × QoS/3000 + 10000 × FairShare + 5000 × min(age / 7 days, 1).
  QoS priority is `debug` 3000, `not_preemptable` 2000, `cpu_only` 1500 and
  1000 for every `preemptable_*` tier, so all `preemptable` jobs get the same
  QoS term (33333) and differ only by fair share and age. Queues are
  considered in the order `debug` ▸ `not_preemptable` ▸ `cpu_only` ▸
  `preemptable` (PriorityTier 300, 200, 150, 50).
- Fair share uses Fair Tree with one share per user (PhD, MSc and external
  alike), so `FairShare = (1 + number of users with more decayed usage) / N`,
  with N the number of users (57 on 2026-12-18): a rank, not an amount.
  Many accounts have little or no usage and rank above everyone who works.
- Usage halves every 7 days.
- Translate it for the user: 0.1 of FairShare is worth 1000 priority points,
  which equals about 1.4 days of waiting in the queue.

Run `bash scripts/fairshare_rank.sh`. It compares the user's `FairShare` with
the **comparison users** (users with more `RawUsage` than the user, plus users
with jobs running now) and prints:

- **Good:** beats all, or more than 70%, of the comparison users;
- **Very good:** beats more than 50% of all users on the cluster;
- a verdict `VERY GOOD`, `GOOD` or `NEITHER`, and the priority points from
  fair share.

Run it before every submission, because the final report must include it.

## Job scripts

Every SLURM job script lives in a folder called `slurm/` at the root of the
repository it belongs to, and its name ends in `.sbatch.sh`
(e.g. `slurm/train_resnet.sbatch.sh`). Write them as files instead of long
`--wrap` strings, so they can be inspected and resubmitted.

- **Look first.** If the repository already has `slurm/*.sbatch.sh` files,
  reuse or adapt one and follow its conventions. Replace old partition
  names (`normal`, `bulk`, `cpu`) and any `--qos`, `--constraint` or
  `--prefer` lines you find.
- **The template is a hint.** `templates/chained_array.sbatch.sh` shows how to
  write new scripts when none fits: the user's own job script plus the
  chained-array settings, on `preemptable`. Copy what applies; do not submit
  it as-is.
- **Generic scripts take the command as arguments.** The script runs `"$@"`,
  so one script serves many runs:
  `sbatch slurm/gpu_job.sbatch.sh python train.py --config cfg.yaml`.
  Partition, `--gres`, `vram`, `--mem` and CPUs given on the `sbatch`
  command line override the `#SBATCH` lines, which is how you apply the tier
  chosen at submission time.
- **Shared setup goes into sourced helpers.** Put anything several jobs need
  into `.sh` files under `slurm/` and `source` them from each job script.
  Prefer this to copying the same lines into many scripts. Typical helpers
  are `slurm/libraries_setup.sh`, which makes system libraries available,
  and `slurm/datasets_links.sh`, which creates symlinks in the repository's
  datasets folder pointing to where the data lives on the cluster. Because
  the paths are relative, submit from the repository root.
- **Safe to rerun.** A preempted job restarts from the first line: setup
  steps must not fail when repeated, and the program must resume from its
  latest checkpoint. `SLURM_RESTART_COUNT` tells how often it was requeued.
- **Keep the user's directives:**
  - `--output=./logs/slurm/%x-%j.out` and `--error=./logs/slurm/%x-%j.err`,
    or `%x-%A_%a` for arrays, with `--open-mode=append` so a requeued job
    keeps its earlier log. Create `logs/slurm/` before submitting.
  - `--mem`, `--cpus-per-gpu`, and the GPU pair from "Choosing the GPU and
    the VRAM declaration": `--gres=gpu:[<model>:]N` and `--comment=vram=<size>`.
  - `--requeue`.
  - `--mail-user=discord` with the `--mail-type` list from the template
    (it includes `REQUEUE`).
- Set `--job-name` and `--partition` for every job, and never `--time` or
  `--qos`.
- Size CPUs and memory to the job; if unsure, look at what a similar past
  job used: `seff <jobid>` or `sacct -j <jobid> -o MaxRSS,TotalCPU,Elapsed`.
  Oversized `--mem` is the most common reason a job cannot start on idle
  GPUs.
- `--signal=B:USR1@600` together with the template's trap forwards SIGUSR1 to
  the program ten minutes before the time limit, so it can write a final
  checkpoint. Preemption gives no such warning, so periodic checkpoints
  remain the primary safeguard.
- Never set `CUDA_VISIBLE_DEVICES`: Slurm already exposes only the job's
  GPUs. For multi-GPU jobs, check that the code uses all of them (e.g.
  `torch.cuda.device_count()`).
- Submit with `sbatch --parsable slurm/<name>.sbatch.sh ...` and report the
  job ID back. For dependent stages use `--dependency=afterok:<jobid>`.

## Monitoring and troubleshooting

- Pending reasons (`%R` in `squeue`):
  - `Priority` is shown even for the highest-priority pending job when it is
    really blocked by RAM or CPUs. Before telling the user they are "behind
    others", check `sprio -l` and the node's free RAM
    (`scontrol show node <n>`: `RealMemory` minus the `mem` in `AllocTRES`,
    or section 1 of the availability script).
  - `Resources`: no node has the GPUs, CPUs and RAM free.
  - `ReqNodeNotAvail`: the pinned node is busy or drained; rerun the
    snapshot and move to the next node in the order (still pinned).
  - `QOSMaxGRESPerUser`, `QOSMaxJobsPerUserLimit` and similar: a per-user
    limit on `debug` or `not_preemptable`.
- **Start estimates are unreliable.** `sbatch --test-only` predicted a start
  the next evening (listing `Preempts: 40714,40698,40756`) for a job that,
  submitted for real, started in 49 seconds. `squeue --start` estimates of
  one pending job moved from 18:21 to 05:27 the next day and back to 14:19
  within 10 minutes. Trust the availability script's reasoning and a
  `Preempts:` line more than a printed time.
- `scontrol update` of partition, QoS, comment, `--gres`, memory, CPUs or
  nodes is rejected by policy: cancel and resubmit (safety rule 4). Name,
  mail settings, hold and release still work.
- A job that "started over" was preempted and requeued: check its log for
  the restart and `SLURM_RESTART_COUNT`.
- Follow logs with `tail -n 50 <logfile>`; do not leave `tail -f` running.
- In a chained array, if a task fails for a reason that will repeat (a crash,
  not a time-out), the next task will fail the same way. Report it and,
  following safety rule 4, offer to cancel the remaining tasks of that array.
- Show `sacct` state and exit code when a job ends unexpectedly. `TIMEOUT`
  is expected for every task of a chained array except the last one.
- Nodes go down or are drained often (between 2026-12-01 and 2026-12-16
  every node was out at least once, for up to 12 days). Check `sinfo -R`
  before relying on a model.
- `/var/log/slurm/slurm_jobcomp.log` is readable by everyone and records
  finished jobs; `slurmctld.log` is root-only.

## Reporting

After each action, tell the user briefly what you ran, the job IDs involved
and the relevant outcome (state, pending reason, start estimate, errors).
Quote command output when it matters; do not paraphrase numbers.

Whenever you submitted jobs, your final message must also state:

- **What you decided to run:** partition, single job or chained array (with
  the number of tasks), GPU model and count, the `vram` declared and the
  real peak it covers, the resulting tier/QoS, CPUs and memory, the job
  script used and the job IDs.
- **Why this node:** the nodes tried in order and why the smaller ones were
  passed over (e.g. "caladan: 2G RAM free; magrathea: now, preempting
  41398_0"), and whether the job is `R`.
- **Preempted jobs:** every job your submission preempted, with job ID,
  owner and QoS (from step 6 of "Starting fast on preemptable"), or "none".
  This is a notification, not a question.
- **Risk:** the job runs on its own tier, so only `debug` and
  `not_preemptable` jobs can preempt it; say whether `not_preemptable` is
  open.
- **Fair share:** the verdict (`VERY GOOD`, `GOOD` or `NEITHER`) with the
  numbers behind it, e.g. "GOOD: beats 9 of 12 comparison users (75%),
  18 of 56 other users overall (32%)", and what it means in days of queue age
  if the job is pending.

## Cluster details

Facts about this cluster that the sections above do not cover. They exist to
make submissions pass the cluster's checks. Where they seem to touch a rule
above, the rule above decides how you behave.

### Nodes and billing

| Node | Model | GPUs | CPUs | RAM (`RealMemory`) | RAM per GPU | Billing per GPU-hour: `debug`, `preemptable` / `not_preemptable` |
| --- | --- | --- | --- | --- | --- | --- |
| caladan | `l4` | 8 | 192 | 188000M | ~22.9G | 20 / 25 |
| magrathea | `quadro_rtx_6000` | 8 | 112 | 257531M | ~31G | 20 / 25 |
| akira | `nvidia_rtx_a6000` | 6 | 256 | 515570M | ~84G | 28 / 35 |
| arrakis | `rtx_pro_6000` | 6 | 192 | 385000M | ~63G | 48 / 60 |

- GPU billing is 16 plus the model weight (L4 4, Quadro 4, A6000 12,
  RTX PRO 32) on `debug` and `preemptable`, and 20 plus 5/5/15/40 on
  `not_preemptable`. Each CPU adds 0.32 per hour. RAM is free.
- Usage = billing × hours, for the GPU **actually allocated**: a job that
  borrows an A6000 pays the A6000 rate, whatever its `vram`.
- Allocated CPUs and GPUs count even when idle, so do not request more than
  the job uses.
- `cpu_only` jobs run on the same four nodes and are never preempted; they
  often hold most of a node's RAM.

### Submission checks

Every submission is validated, and a request that breaks these rules is
rejected with an explanation.

| Allowed | Rejected |
| --- | --- |
| `--gres=gpu:N`, `--gres=gpu:MODEL:N`, `--gpus-per-node` | `--gpus`, `--gpus-per-task`, `--gpus-per-socket`, mixed GPU lists |
| `--comment=vram=…` on every GPU job, nothing else in the comment | GPU jobs without a VRAM declaration; decimal values such as `1.5G`; more than 95G |
| One node; `--nodelist` naming one of caladan, magrathea, akira, arrakis | Multi-node (`-N` > 1) and heterogeneous jobs, also for CPU-only work |
| `--ntasks` + `--cpus-per-task`, or `--cpus-per-gpu` | `--ntasks-per-socket`, `-per-core`, `-per-board`, `-per-gpu` layouts |
| Exactly one of `--mem`, `--mem-per-cpu` (at most 4000M), `--mem-per-gpu` | `--mem=0` on GPU jobs; several memory options together |
| Up to 16 CPUs and 48G of RAM per GPU | More CPUs or RAM per GPU |
| `sbatch` on every partition; `srun --pty` / `salloc` on `debug`, `cpu_only` | Interactive jobs on `preemptable`, `not_preemptable` |
| Only the CPUs, RAM and GPUs needed | `--exclusive` (all variants), `--core-spec`, `--thread-spec`, `--constraint`, `--prefer` |

- Never set `--qos`: it is assigned by the submission script and overrides
  any value. The `msc_*`, `external_*` and `bulk_*` QoS are legacy.
- Requests that could never start are rejected at submission, e.g. 4 GPUs
  on `not_preemptable` or 2 hours on `debug`.
- `sbatch --test-only` reports the partition as `preemptable`.

## When the cluster disagrees with this skill

Cluster rules change from time to time (this policy replaced the
`bulk`/`normal` one in late 2026). If a command fails, a submission is
rejected, or the cluster otherwise behaves differently from what this skill
describes (partitions, limits, tiers, preemption, accepted options), report
the difference to the user: quote what the skill says and what the cluster
actually did. Useful sources of truth, readable by everyone:
`/etc/slurm/slurm.conf`, `/etc/slurm/job_submit.lua` (tier routing and
submission checks), `sacctmgr show qos`, `scontrol show config`. Follow the
cluster's actual behaviour for the task at hand, and do not invent
workarounds that break the rules above.
