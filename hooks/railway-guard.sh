#!/usr/bin/env bash
# PreToolUse(Bash) hook for Claude Code: environment-aware guard for the Railway CLI.
#
# Default policy:
#   - Read-only railway commands        -> defer (no guard, normal handling)
#       status, logs, list, variables list, link, metrics, docs, whoami, ...
#   - Shared-DB / shell commands        -> DENY in every environment
#       (connect, run, shell, ssh) -- these reach your live database /
#       container with real credentials and can mutate data irreversibly.
#   - Catastrophic / cross-env commands -> DENY in every environment
#       (project delete, environment delete, service delete, volume/bucket
#       delete) -- these are irreversible and tear down resources (and their
#       data) regardless of the active environment.
#   - Other mutating commands           -> environment-conditional
#       (up/deploy/redeploy/down, variable set/delete, domain/service mgmt):
#         a "deny" environment (default: production) -> DENY
#         any other environment (e.g. staging)       -> ASK
#   - Environment cannot be determined  -> fail closed -> DENY.
#
# Only railway invocations in COMMAND POSITION are guarded -- the first command
# token of a segment, the contents of a `$(...)`/backtick substitution, or the
# inner command of a shell runner (`bash -c '...'`, `eval "..."`). A bare mention
# of "railway" as an argument to another command (a commit message, an echo,
# `grep railway`) is NOT an invocation and is left alone.
#
# Why a hook and not just permissions.deny/ask: static permission rules match
# the command TEXT, but `railway redeploy` carries no environment in its text --
# it acts on whatever environment the directory is linked to. Only a hook can
# resolve the target environment at call time and choose deny vs ask.
#
# Configuration (environment variables):
#   RAILWAY_GUARD_DENY_ENVS   space-separated env names that are hard-denied for
#                             mutating commands (default: "production prod").
#   RAILWAY_CONFIG_FILE       path to the Railway CLI config that stores the
#                             per-directory link (default: ~/.railway/config.json).
#
# Decision is emitted as PreToolUse JSON on stdout:
#   {"hookSpecificOutput":{"hookEventName":"PreToolUse",
#     "permissionDecision":"deny|ask","permissionDecisionReason":"..."}}
# For deferred (read-only / non-railway) commands the hook prints nothing and
# exits 0, leaving the normal permission flow untouched.
#
# Requires: bash, jq.

set -uo pipefail

RAILWAY_CONFIG="${RAILWAY_CONFIG_FILE:-$HOME/.railway/config.json}"
DENY_ENVS="${RAILWAY_GUARD_DENY_ENVS:-production prod}"

emit() { # $1=decision (deny|ask)  $2=reason
  jq -nc --arg d "$1" --arg r "$2" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:$d,permissionDecisionReason:$r}}'
  exit 0
}

is_deny_env() { # $1=env name -> 0 if it is a hard-deny environment
  local e
  for e in $DENY_ENVS; do [ "$1" = "$e" ] && return 0; done
  return 1
}

dequote() { # strip one layer of surrounding single/double quotes from $1
  local s="$1"
  s="${s#\"}"; s="${s%\"}"
  s="${s#\'}"; s="${s%\'}"
  printf '%s' "$s"
}

payload="$(cat)"
tool="$(printf '%s' "$payload" | jq -r '.tool_name // ""' 2>/dev/null || true)"
[ "$tool" = "Bash" ] || exit 0

command="$(printf '%s' "$payload" | jq -r '.tool_input.command // ""' 2>/dev/null || true)"
[ -n "$command" ] || exit 0

# Quick bail: the bare word railway must appear at all (cheap pre-filter).
printf '%s' "$command" | grep -Eqw 'railway' || exit 0

payload_cwd="$(printf '%s' "$payload" | jq -r '.cwd // ""' 2>/dev/null || true)"

# Resolve the linked environment for this directory from the railway config.
# Prefers an entry whose path is a prefix of the command's cwd; falls back to a
# single distinct environmentName if the project is linked in exactly one place.
linked_env_for_cwd() {
  [ -f "$RAILWAY_CONFIG" ] || return 1
  local env
  if [ -n "$payload_cwd" ]; then
    env="$(jq -r --arg cwd "$payload_cwd" '
      .projects // {} | to_entries
      | map(select(($cwd == .key) or ($cwd | startswith(.key + "/"))))
      | (max_by(.key | length) | .value.environmentName) // empty
    ' "$RAILWAY_CONFIG" 2>/dev/null)"
    [ -n "$env" ] && { printf '%s' "$env"; return 0; }
  fi
  # No cwd match: accept only an unambiguous single environment.
  env="$(jq -r '
    [.projects // {} | .[].environmentName] | unique
    | if length == 1 then .[0] else empty end
  ' "$RAILWAY_CONFIG" 2>/dev/null)"
  [ -n "$env" ] && { printf '%s' "$env"; return 0; }
  return 1
}

# ---- classify each railway segment; keep the strictest decision -------------
# strictness order: deny > ask > defer
overall="defer"
overall_reason=""
promote() { # $1=decision $2=reason  -- raise overall to the stricter of the two
  case "$1" in
    deny) overall="deny"; overall_reason="$2" ;;
    ask)  [ "$overall" = "deny" ] || { overall="ask"; overall_reason="$2"; } ;;
  esac
}

# Expand command substitution -- $(...) and `...` -- into their OWN segments so
# an inner railway invocation lands in command position. Plain quotes are NOT
# unwrapped here: a railway mention inside a string literal is not an invocation.
scan="$(printf '%s' "$command" | sed -E 's/\$\(|`|\)/\n/g')"

# Then split on shell command separators; each piece is one command context.
IFS=$'\n' read -rd '' -a segments < <(
  printf '%s' "$scan" | sed -E 's/\&\&|\|\||;|\|/\n/g'; printf '\0'
)

runner_re='^(bash|sh|zsh|dash|ksh|eval|env|nohup|nice|timeout|xargs)$'

for seg in "${segments[@]}"; do
  printf '%s' "$seg" | grep -Eqw 'railway' || continue

  read -ra toks <<< "$seg"
  [ "${#toks[@]}" -gt 0 ] || continue

  # Walk to the command token. Skip leading VAR=val assignments. If we hit a
  # shell runner (bash -c / eval / ...), step past it and its option flags and
  # treat what follows as the inner command -- this exposes `bash -c 'railway'`.
  k=0
  stripq=0
  while [ "$k" -lt "${#toks[@]}" ]; do
    tk="${toks[$k]}"
    if [[ "$tk" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then k=$((k+1)); continue; fi
    base="${tk##*/}"
    if [[ "$base" =~ $runner_re ]]; then
      stripq=1; k=$((k+1))
      while [ "$k" -lt "${#toks[@]}" ] && [[ "${toks[$k]}" == -* ]]; do k=$((k+1)); done
      continue
    fi
    break
  done
  [ "$k" -lt "${#toks[@]}" ] || continue

  # A railway invocation requires railway in command position. When we reduced a
  # shell runner the inner command's words may be quoted -- dequote to compare.
  cmd_tok="${toks[$k]}"
  [ "$stripq" -eq 1 ] && cmd_tok="$(dequote "$cmd_tok")"
  cmdbase="${cmd_tok##*/}"
  [ "$cmdbase" = "railway" ] || continue
  ri=$k

  # First two non-flag tokens after railway -> sub1/sub2; capture an explicit
  # -e/--environment anywhere after it. Dequote values so `delete'` or
  # `"production"` still classify.
  sub1=""; sub2=""; explicit_env=""
  skip_next=0
  for ((j=ri+1; j<${#toks[@]}; j++)); do
    t="$(dequote "${toks[$j]}")"
    if [ "$skip_next" -eq 1 ]; then skip_next=0; continue; fi
    case "$t" in
      -e=*|--environment=*) explicit_env="${t#*=}"; continue ;;
      -e|--environment)     explicit_env="$(dequote "${toks[$((j+1))]:-}")"; skip_next=1; continue ;;
      -p|--project|-s|--service|-w|--workspace|-t|--team) skip_next=1; continue ;;
      --) continue ;;
      -*) continue ;;
      *)  if [ -z "$sub1" ]; then sub1="$t"; elif [ -z "$sub2" ]; then sub2="$t"; fi ;;
    esac
  done

  has_set_flag=0
  for ((j=ri+1; j<${#toks[@]}; j++)); do
    case "$(dequote "${toks[$j]}")" in --set|--set=*|--set-from-stdin) has_set_flag=1 ;; esac
  done

  decision=""; klass=""
  case "$sub1" in
    run|shell|connect|ssh) decision="deny"; klass="shared-DB/shell access" ;;
    delete|remove|rm)      decision="deny"; klass="project deletion" ;;
    environment|env)
      case "$sub2" in delete|remove|rm) decision="deny"; klass="environment deletion" ;; esac ;;
    volume|volumes|bucket|buckets)
      case "$sub2" in delete|remove|rm) decision="deny"; klass="volume/bucket deletion" ;; esac ;;
    service|services)
      case "$sub2" in delete|remove|rm) decision="deny"; klass="service deletion" ;; esac ;;
  esac

  if [ -z "$decision" ]; then
    mutating=""
    case "$sub1" in
      up|deploy|redeploy|down) mutating="deploy/redeploy" ;;
      add)                     mutating="resource add" ;;
      deployment|deployments)
        case "$sub2" in up|deploy|redeploy) mutating="deploy/redeploy" ;; esac ;;
      variable|variables)
        case "$sub2" in set|delete|remove|rm) mutating="variable change" ;; esac
        [ "$has_set_flag" -eq 1 ] && mutating="variable change" ;;
      domain|domains)
        case "$sub2" in add|delete|remove|rm|update) mutating="domain change" ;; esac ;;
      service|services)
        case "$sub2" in create|new) mutating="service change" ;; esac ;;
      environment|env)
        case "$sub2" in new|create) mutating="environment change" ;; esac ;;
    esac
    if [ -n "$mutating" ]; then
      env="${explicit_env:-$(linked_env_for_cwd || true)}"
      if [ -z "$env" ]; then
        decision="deny"; klass="$mutating (target environment undetermined — failing closed)"
      elif is_deny_env "$env"; then
        decision="deny"; klass="$mutating against $env"
      else
        decision="ask"; klass="$mutating against $env"
      fi
    fi
  fi

  [ -n "$decision" ] && promote "$decision" "Railway guard: $klass (\`$(printf '%s' "$seg" | sed -E 's/^[[:space:]]+//;s/[[:space:]]+$//')\`)."
done

case "$overall" in
  deny) emit deny "${overall_reason} Blocked per Railway guard policy. Surface this to the user — do not work around the hook." ;;
  ask)  emit ask  "${overall_reason} Confirm with the user before proceeding." ;;
  *)    exit 0 ;;
esac
