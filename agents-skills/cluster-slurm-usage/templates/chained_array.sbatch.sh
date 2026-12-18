#!/bin/bash
# HINT for writing new job scripts, not a file to submit as-is. Copy it to
# <repo>/slurm/<name>.sbatch.sh, adapt it, and submit from the repository root:
#
#   sbatch slurm/<name>.sbatch.sh python train.py --resume latest ...
#
# The command to run is passed as arguments and executed as "$@".
#
# As written, this is a long run on `preemptable`: a job array whose tasks run
# one at a time (%1). Each task gets the partition's full 5-day limit and
# resumes from the checkpoint left by the previous one. 0-1%1 = up to 10 days.
# For a run of at most 5 days, drop --array and --open-mode and use %x-%j
# instead of %x-%A_%a in --output/--error.
#
# Any task may be preempted after its first 3 hours and requeued. It then
# restarts from the first line of this script, so every line must be safe to
# run again. With %1 a requeued task waits while another task of the array
# runs; that is fine, because every task resumes from the latest checkpoint.
#
# The program must:
#   - resume from its latest checkpoint when one exists;
#   - save checkpoints periodically and on SIGUSR1 (sent 10 min before the limit);
#   - when finished, create the file named by $DONE_FILE (if set), so that the
#     remaining array tasks exit at once. Pass it with
#     sbatch --export=ALL,DONE_FILE=runs/<name>/DONE ...
#
# No --time on purpose: the partition default, which equals its maximum, applies.
#
# GPU: --gres and --comment=vram together set the VRAM tier, which decides
# where the job may run and whom it may preempt (see "Choosing the GPU and
# the VRAM declaration" in SKILL.md). Always pin the model of the node chosen
# (caladan -> magrathea -> akira -> arrakis, the first that starts the job
# within 5 minutes), so the job runs on its own tier and never borrows. Here:
# an RTX A6000, so the job is preemptable_47g; vram is the node's lower bound
# (25G here) or the measured peak plus margin if higher, at most the model's
# capacity. Whole G or M only.
# Keep #SBATCH lines free of trailing comments.

#SBATCH --job-name=gpu_job
#SBATCH --partition=preemptable
#SBATCH --array=0-1%1
#SBATCH --mem=32G
#SBATCH --output=./logs/slurm/%x-%A_%a.out
#SBATCH --error=./logs/slurm/%x-%A_%a.err
#SBATCH --open-mode=append
#SBATCH --gres=gpu:nvidia_rtx_a6000:1
#SBATCH --comment=vram=30G
#SBATCH --cpus-per-gpu=8
#SBATCH --requeue
#SBATCH --signal=B:USR1@600
#SBATCH --mail-user=discord
#SBATCH --mail-type=BEGIN,END,FAIL,REQUEUE,TIME_LIMIT,TIME_LIMIT_50,TIME_LIMIT_80,TIME_LIMIT_90

set -euo pipefail

# Setup shared by several jobs lives in sourced helpers under slurm/.
# Ensure system libraries are available
source slurm/libraries_setup.sh

# Create the mappings for the datasets
source slurm/datasets_links.sh

echo "[${SLURM_CLUSTER_NAME}] ${SLURM_JOB_NAME} (${SLURM_JOB_ID}) task ${SLURM_ARRAY_TASK_ID:-none} on ${SLURMD_NODENAME} at $(date -Is), restart ${SLURM_RESTART_COUNT:-0}"

if [[ -n "${DONE_FILE:-}" && -f "$DONE_FILE" ]]; then
    echo "run already complete (${DONE_FILE} exists); exiting"
    exit 0
fi

"$@" &
child=$!

# Forward the pre-time-limit warning to the program so it can checkpoint,
# and stop it cleanly if the job is cancelled or preempted.
trap 'kill -USR1 "$child" 2>/dev/null || true' USR1
trap 'kill -TERM "$child" 2>/dev/null || true; exit 143' TERM

# A trapped signal interrupts `wait`; keep waiting until the program really exits.
status=0
while true; do
    wait "$child" && status=0 || status=$?
    kill -0 "$child" 2>/dev/null || break
done
exit "$status"
