#!/bin/sh
# Seed the agent's Hermes home on first boot. Idempotent. The same script
# serves every hermes overlay: agent identity comes from the per-overlay
# /seed contents (SOUL.md, optional cron-jobs.tsv, config.yaml.tmpl).
set -eu
DATA=/opt/data
SEED=/seed

if [ ! -f "$DATA/config.yaml" ]; then
  cp "$SEED/config.yaml.tmpl" "$DATA/config.yaml"
  echo "seeded config.yaml"
fi

# SOUL.md is git-managed identity: re-copy on every start so reviews/policy
# edits in git take effect on the next pod restart (config.yaml below is NOT
# re-copied — it accumulates imperative runtime state on the PVC).
cp "$SEED/SOUL.md" "$DATA/SOUL.md"
echo "seeded SOUL.md"

# GitOps repo bootstrap for overlays that publish PRs: gated on the GitHub
# App env vars (GH_APP_ID / GH_APP_INSTALLATION_ID / GH_APP_PRIVATE_KEY_B64),
# which only such overlays define; others skip this block entirely. Without
# this, a fresh PVC left the agent with GH_WORKDIR missing and no way to
# work a ticket (observed 2026-11-11). Idempotent with infosec's
# gh-review.py lazy clone: first clone wins, the other sees .git and skips.
# NB: the clone carries an installation token (1h expiry) in its remote URL;
# publishing (gh-pr.py) mints its own fresh token per run, and fetches must
# use `sh /opt/data/.local/bin/git-fetch-origin.sh` which re-mints.
ensure_gitops_repo() {
  [ -n "${GH_APP_ID:-}" ] || return 0
  [ -n "${GH_APP_INSTALLATION_ID:-}" ] || return 0
  [ -n "${GH_APP_PRIVATE_KEY_B64:-}" ] || return 0
  repo="${GH_PR_REPO:-nullvar2000/kubernetes}"
  workdir="${GH_WORKDIR:-/opt/data/k8s-repo}"
  if [ ! -d "$workdir/.git" ]; then
    token=$(python3 "$SEED/gitops-token.py") || {
      echo "WARN: could not mint GitHub App token (skipping gitops clone)"
      return 0
    }
    git clone --filter=blob:none \
      "https://x-access-token:${token}@github.com/${repo}" "$workdir" || {
      echo "WARN: gitops clone failed (continuing)"
      return 0
    }
    git -C "$workdir" remote set-url origin "https://github.com/${repo}"
    echo "cloned gitops repo $repo at $(git -C "$workdir" rev-parse --short HEAD)"
  else
    echo "gitops repo already present at $workdir"
  fi
  mkdir -p "$BIN"
  # copied (not symlinked): /seed is unmounted once the pod is running, and
  # the agent uses these for fetches mid-session.
  cp "$SEED/gitops-token.py" "$SEED/git-fetch-origin.sh" "$BIN/"
  # ConfigMap copies land 664; make the fetch helper directly executable (the
  # SOUL.md/AGENTS.md convention). Runs every pod start → repairs existing PVCs.
  # CHOWN/FOWNER were added to seed-agent on 2026-11-22: this initContainer runs
  # as root but root-without-FOWNER chmod on a hermes-owned file fails EPERM.
  chmod 755 "$BIN/git-fetch-origin.sh" 2>/dev/null || echo "WARN: chmod git-fetch-origin.sh failed (need FOWNER)"
}

BIN=/opt/data/.local/bin
ensure_gitops_repo

ensure_cron() {
  name="$1"; schedule="$2"; prompt="$3"; deliver="${4:-}"
  # Resolve the delivery target: empty = don't touch (preserve existing; for
  # brand-new jobs Hermes' own default applies). `home` is an alias for the
  # Mattermost home channel; anything else is passed through verbatim (the
  # hermes target grammar: local | origin | mattermost:<id> | ...).
  target=""
  if [ -n "$deliver" ]; then
    case "$deliver" in
      home)
        if [ -n "${MATTERMOST_HOME_CHANNEL:-}" ]; then
          target="mattermost:${MATTERMOST_HOME_CHANNEL}"
        else
          echo "WARN: cron '$name' wants deliver 'home' but MATTERMOST_HOME_CHANNEL is unset (leaving deliver untouched)"
        fi
        ;;
      *) target="$deliver" ;;
    esac
  fi

  if hermes cron list 2>/dev/null | grep -qi "$name"; then
    # Existing job on the PVC: reconcile its delivery target if one is
    # declared. Read current id + deliver via python (cron list output is
    # ANSI-colored); `deliver` may be a string or a list in the record
    # (hermes_cli coalesces null to ["local"]), normalize both to a string.
    if [ -z "$target" ]; then
      echo "cron job '$name' already present (deliver untouched)"
      return 0
    fi
    current=$(CRON_NAME="$name" python3 - <<'PY' 2>/dev/null
import os
from cron.jobs import list_jobs
for j in list_jobs(include_disabled=True):
    if j.get("name") == os.environ["CRON_NAME"]:
        d = j.get("deliver")
        if isinstance(d, list):
            d = ",".join(str(x) for x in d)
        print(j.get("id", ""), d or "local")
        break
PY
) || current=""
    if [ -z "$current" ]; then
      echo "WARN: cron '$name' present but current deliver unreadable (skipping reconcile)"
      return 0
    fi
    jid=${current%% *}
    cur=${current#* }
    if [ "$cur" = "$target" ]; then
      echo "cron job '$name' deliver already $target"
    elif [ -n "$jid" ] && hermes cron edit "$jid" --deliver "$target" >/dev/null 2>&1; then
      echo "reconciled cron '$name' deliver: $cur -> $target"
    else
      echo "WARN: could not reconcile cron '$name' deliver to $target (continuing)"
    fi
    return 0
  fi

  # Paused canary: the operator resumes the jobs after first-boot setup
  # (Mattermost home channel + model verification) so pre-dispatch validation
  # does not immediately block on an unconfigured platform.
  if [ -n "$target" ]; then set -- --deliver "$target"; else set --; fi
  hermes cron create "$schedule" "$prompt" \
    --name "$name" --paused \
    --paused-reason "Awaiting first-boot setup (Mattermost + model verification)" \
    "$@" \
    || echo "WARN: could not seed cron '$name' (continuing; operator can create it manually)"
}

# Cron jobs are data, not code: per-overlay /seed/cron-jobs.tsv, one job per
# line, tab-separated name/schedule/prompt/deliver (prompts contain spaces,
# no tabs). The 4th deliver field is optional: empty = don't touch an existing
# job's delivery target; `home` expands to mattermost:${MATTERMOST_HOME_CHANNEL}
# (never put ${...} literals in the tsv itself — Flux envsub); other values
# follow the hermes target grammar verbatim. No ${...} literals anywhere in
# the file. Overlays without scheduled jobs simply omit the file.
if [ -f "$SEED/cron-jobs.tsv" ]; then
  while IFS="$(printf '\t')" read -r name schedule prompt deliver; do
    [ -n "$name" ] || continue
    ensure_cron "$name" "$schedule" "$prompt" "$deliver"
  done < "$SEED/cron-jobs.tsv"
fi

# This initContainer runs as root (image default) but the gateway/cron
# scheduler drop to the `hermes` user (uid 1000). Root-owned files broke
# every scheduled fire (EACCES on the cron fire-fence locks, incident
# 2026-11-03: jobs silently failed for 21h). Re-own anything root-created,
# including stale contamination from imperative operator execs.
find "$DATA" -user root -exec chown hermes:hermes {} + 2>/dev/null || true

echo "hermes seed complete"
