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

ensure_model() {
  # Desired inference model is git-owned (per-overlay agent.env), but the model
  # lives in $DATA/config.yaml — runtime state hermes rewrites (its own writer
  # tightened that file to 0640 hermes:hermes, hence seed-agent's DAC_OVERRIDE).
  # Reconcile on every pod start, exactly like SOUL.md is re-copied.
  # NB: HERMES_MODEL is deliberately NOT used: the A2A/gateway path resolves the
  # model from config.yaml only (tui_gateway/server.py:_config_model_target).
  [ -n "${HERMES_MODEL_DEFAULT:-}" ] || return 0
  current=$(hermes config get model.default 2>/dev/null | tail -1 | tr -d '[:space:]')
  if [ "$current" = "$HERMES_MODEL_DEFAULT" ]; then
    echo "model.default already $HERMES_MODEL_DEFAULT"
  elif hermes config set model.default "$HERMES_MODEL_DEFAULT" >/dev/null 2>&1; then
    echo "reconciled model.default: ${current:-<unset>} -> $HERMES_MODEL_DEFAULT"
  else
    echo "WARN: could not set model.default (need DAC_OVERRIDE? continuing)"
    return 0
  fi
  if [ -n "${HERMES_MODEL_CONTEXT:-}" ]; then
    hermes config set model.context_length "$HERMES_MODEL_CONTEXT" >/dev/null 2>&1 \
      || echo "WARN: could not set model.context_length (continuing)"
  fi
}
ensure_model

ensure_reasoning_effort() {
  # Thinking-depth cap, git-owned (per-overlay agent.env) and reconciled into
  # config.yaml exactly like model.default. Levels: none minimal low medium
  # high xhigh max ultra (hermes clamps to what the wire accepts). muse's chat
  # template defaults to xhigh when nothing is sent and has no off switch, so
  # leaving this unset = xhigh on every turn. `hermes config set` prints a
  # stale "not a recognized config key" notice (agent.reasoning_effort IS read
  # for every surface by resolve_reasoning_config) but saves and exits 0.
  [ -n "${HERMES_REASONING_EFFORT:-}" ] || return 0
  current=$(hermes config get agent.reasoning_effort 2>/dev/null | tail -1 | tr -d '[:space:]')
  if [ "$current" = "$HERMES_REASONING_EFFORT" ]; then
    echo "agent.reasoning_effort already $HERMES_REASONING_EFFORT"
  elif hermes config set agent.reasoning_effort "$HERMES_REASONING_EFFORT" >/dev/null 2>&1; then
    echo "reconciled agent.reasoning_effort: ${current:-<unset>} -> $HERMES_REASONING_EFFORT"
  else
    echo "WARN: could not set agent.reasoning_effort (continuing)"
  fi
}
ensure_reasoning_effort

# Retired mcp_servers entries: config.yaml is seeded only on first boot (see
# top), so entries deleted from the template survive on existing PVCs. The
# fastcrw entry was removed 2026-12-26 — no hermes agent key carries the
# fastcrw MCP grant (LiteLLM object_permission.mcp_servers = ["bookstack"]
# only) and the PE retried the guaranteed-403 connection on every MCP connect
# cycle (~1 min/task). Line-based block removal (no yaml round-trip: hermes
# owns this file's shape). Add further retired entries to RETIRED_MCP.
strip_retired_mcp() {
  [ -f "$DATA/config.yaml" ] || return 0
  out=$(RETIRED_MCP="fastcrw" python3 - "$DATA/config.yaml" <<'PY'
import os, sys
retired = {t for t in os.environ.get("RETIRED_MCP", "").split(",") if t.strip()}
path = sys.argv[1]
lines = open(path).read().splitlines(keepends=True)
drop, i = set(), 0
while i < len(lines):
    if lines[i].rstrip("\r\n") == "mcp_servers:":
        i += 1
        entry = None
        while i < len(lines):
            nxt = lines[i]
            if not nxt.startswith("  ") or nxt.rstrip("\r\n") == "":
                break  # dedent/blank: end of the mcp_servers section
            if nxt.startswith("  ") and not nxt.startswith("   ") and nxt.rstrip("\r\n").endswith(":"):
                entry = nxt.strip().rstrip(":")  # section-level key, e.g. "fastcrw"
            if entry in retired:
                drop.add(i)
            i += 1
        continue
    i += 1
removed = sorted({l.strip().rstrip(":") for j, l in enumerate(lines)
                  if j in drop and l.startswith("  ") and not l.startswith("   ")})
if drop:
    open(path, "w").writelines([l for j, l in enumerate(lines) if j not in drop])
    print("stripped mcp_servers: " + ", ".join(removed))
else:
    print("no retired mcp_servers entries present")
PY
) || out="WARN: python3 could not parse config.yaml (mcp cleanup skipped)"
  echo "$out"
}
strip_retired_mcp

ensure_cron() {
  name="$1"; schedule="$2"; prompt="$3"; deliver="${4:-}"; model="${5:-}"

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
    # Existing job on the PVC: reconcile its delivery target and model pin if
    # declared (empty field = leave the existing value untouched — an empty
    # model must NOT unpin). Read current id + deliver + model via python
    # (cron list output is ANSI-colored); `deliver` may be a string or a list
    # in the record (hermes_cli coalesces null to ["local"]), normalize both
    # to a string.
    current=$(CRON_NAME="$name" python3 - <<'PY' 2>/dev/null
import os
from cron.jobs import list_jobs
for j in list_jobs(include_disabled=True):
    if j.get("name") == os.environ["CRON_NAME"]:
        d = j.get("deliver")
        if isinstance(d, list):
            d = ",".join(str(x) for x in d)
        print(j.get("id", ""), d or "local", j.get("model") or "unpinned")
        break
PY
) || current=""
    if [ -z "$current" ]; then
      echo "WARN: cron '$name' present but current deliver/model unreadable (skipping reconcile)"
      return 0
    fi
    jid=${current%% *}
    rest=${current#* }
    cur=${rest%% *}
    cur_model=${rest#* }

    if [ -n "$target" ] && [ "$cur" != "$target" ]; then
      :  # deliver change pending
    else
      target=""
    fi
    if [ -n "$model" ] && [ "$cur_model" != "$model" ]; then
      :  # model change pending
    else
      model=""
    fi

    if [ -z "$target" ] && [ -z "$model" ]; then
      echo "cron job '$name' already present (deliver and model unchanged)"
      return 0
    fi
    if [ -z "$jid" ]; then
      echo "WARN: could not reconcile cron '$name' (no job id; continuing)"
      return 0
    fi
    if [ -n "$target" ]; then set -- --deliver "$target"; else set --; fi
    if [ -n "$model" ]; then set -- "$@" --model "$model"; fi
    if hermes cron edit "$jid" "$@" >/dev/null 2>&1; then
      [ -z "$target" ] || echo "reconciled cron '$name' deliver: $cur -> ${target}"
      [ -z "$model" ] || echo "reconciled cron '$name' model: $cur_model -> $model"
    else
      echo "WARN: could not reconcile cron '$name' (deliver/model; continuing)"
    fi
    return 0
  fi

  # Paused canary: the operator resumes the jobs after first-boot setup
  # (Mattermost home channel + model verification) so pre-dispatch validation
  # does not immediately block on an unconfigured platform.
  if [ -n "$target" ]; then set -- --deliver "$target"; else set --; fi
  if [ -n "$model" ]; then set -- "$@" --model "$model"; fi
  hermes cron create "$schedule" "$prompt" \
    --name "$name" --paused \
    --paused-reason "Awaiting first-boot setup (Mattermost + model verification)" \
    "$@" \
    || echo "WARN: could not seed cron '$name' (continuing; operator can create it manually)"
}

# Cron jobs are data, not code: per-overlay /seed/cron-jobs.tsv, one job per
# line, tab-separated name/schedule/prompt/deliver/model (prompts contain
# spaces, no tabs). The 4th deliver field is optional: empty = don't touch an
# existing job's delivery target; `home` expands to
# mattermost:${MATTERMOST_HOME_CHANNEL} (never put ${...} literals in the tsv
# itself — Flux envsub); other values follow the hermes target grammar
# verbatim. The 5th model field is optional: empty = leave an existing job's
# model pin untouched (never unpin); a value pins/reconciles the job's model
# via `hermes cron edit --model`. No ${...} literals anywhere in the file.
# Overlays without scheduled jobs simply omit the file.
if [ -f "$SEED/cron-jobs.tsv" ]; then
  while IFS="$(printf '\t')" read -r name schedule prompt deliver model; do
    [ -n "$name" ] || continue
    ensure_cron "$name" "$schedule" "$prompt" "$deliver" "$model"
  done < "$SEED/cron-jobs.tsv"
fi

# This initContainer runs as root (image default) but the gateway/cron
# scheduler drop to the `hermes` user (uid 1000). Root-owned files broke
# every scheduled fire (EACCES on the cron fire-fence locks, incident
# 2026-11-03: jobs silently failed for 21h). Re-own anything root-created,
# including stale contamination from imperative operator execs.
find "$DATA" -user root -exec chown hermes:hermes {} + 2>/dev/null || true

echo "hermes seed complete"
