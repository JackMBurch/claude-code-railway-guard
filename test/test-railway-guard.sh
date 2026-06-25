#!/usr/bin/env bash
# Hermetic test harness for hooks/railway-guard.sh.
#
# Feeds mock PreToolUse JSON to the hook and checks the emitted decision.
# Runs NO railway commands and never touches your real ~/.railway/config.json —
# it points RAILWAY_CONFIG_FILE at test/fixtures/config.staging.json (a fake
# config with no credentials). Requires: bash, jq.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="$HERE/../hooks/railway-guard.sh"
FIXTURE="$HERE/fixtures/config.staging.json"
LINKED_CWD="/home/example/project"   # matches the fixture's linked directory

pass=0; fail=0

run() { # $1=label $2=command $3=expected  [$4=tool] [$5=cfg] [$6=cwd]
  local tool="${4:-Bash}" cfg="${5:-$FIXTURE}" cwd="${6:-$LINKED_CWD}" out dec
  out=$(jq -nc --arg c "$2" --arg cwd "$cwd" --arg t "$tool" \
        '{tool_name:$t, cwd:$cwd, tool_input:{command:$c}}' \
        | RAILWAY_CONFIG_FILE="$cfg" bash "$HOOK")
  if [ -z "$out" ]; then dec="defer"; else dec=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision'); fi
  if [ "$dec" = "$3" ]; then pass=$((pass+1)); printf "PASS  %-6s %-11s | %s\n" "$dec" "[$1]" "$2"
  else fail=$((fail+1)); printf "FAIL  got=%-6s want=%-6s [%s] | %s\n      -> %s\n" "$dec" "$3" "$1" "$2" "$out"; fi
}

echo "=== read-only / defer ==="
run nonbash "rm -rf foo"                              defer Edit
run plainls "ls -la"                                  defer
run status  "railway status"                          defer
run logs    "railway logs --build deadbeef -d"        defer
run varlist "railway variables list"                  defer
run linkcmd "railway link -p example -e staging"      defer

echo "=== shared-DB / catastrophic -> deny (both envs) ==="
run runcmd  "railway run 'psql'"                      deny
run shellc  "railway shell"                            deny
run connect "railway connect Postgres"                deny
run delproj "railway delete"                          deny
run delenv  "railway environment delete staging"      deny
run delvol  "railway volume delete some-volume"       deny
run delsvc  "railway service delete web"              deny

echo "=== env-scoped: staging linked -> ask ==="
run redep   "railway redeploy"                        ask
run upcmd   "railway up"                              ask
run addcmd  "railway add --database postgres"         ask
run envnew  "railway environment new preview"         ask
run varset  "railway variables set FOO=bar"           ask
run varsetf "railway variables --set FOO=bar"         ask
run fullp   "/opt/node/bin/railway redeploy"          ask
run chained "cd app && railway redeploy --service web" ask

echo "=== hardening: substitution / shell-runner wrappers are not a bypass ==="
run subst   'echo $(railway redeploy -e production)'  deny
run backt   '`railway redeploy -e production`'        deny
run bashc   "bash -c 'railway redeploy -e production'" deny
run shc     "sh -c \"railway up -e prod\""            deny

echo "=== env-scoped: explicit deny-env (production) -> deny ==="
run redepP  "railway redeploy -e production"          deny
run varsetP "railway variables set FOO=bar --environment production" deny
run upP     "railway up -e prod"                      deny

echo "=== fail-closed: env undetermined -> deny ==="
run failcl  "railway redeploy"                        deny Bash /nonexistent/cfg.json /tmp/unlinked

echo "=== custom RAILWAY_GUARD_DENY_ENVS via fixture (staging treated as deny) ==="
out=$(jq -nc --arg cwd "$LINKED_CWD" '{tool_name:"Bash", cwd:$cwd, tool_input:{command:"railway redeploy"}}' \
      | RAILWAY_CONFIG_FILE="$FIXTURE" RAILWAY_GUARD_DENY_ENVS="production staging" bash "$HOOK")
dec=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision')
if [ "$dec" = "deny" ]; then pass=$((pass+1)); printf "PASS  %-6s %-11s | %s\n" deny "[denyenvs]" "DENY_ENVS includes staging -> railway redeploy"
else fail=$((fail+1)); printf "FAIL  got=%-6s want=deny [denyenvs]\n" "$dec"; fi

echo "=== command-position env-assignment prefix -> still guarded ==="
run envup   "FOO=bar railway up"                      ask
run envprod "env RAILWAY_X=1 railway redeploy -e production" deny

echo "=== false-positive guard: railway only MENTIONED (not command position) -> defer ==="
run gitmsg1 "git commit -m \"railway delete is scary\""  defer
run gitmsg2 "git commit -m \"add railway redeploy guard\"" defer
run gitmsg3 "git commit -m \"the railway delete thing\""   defer
run gitmsg4 "git commit -m \"railway down for maintenance\"" defer
run echodoc "echo \"see railway docs for details\""   defer
run printfu "printf \"deploy via railway up\\n\""     defer
run grepr   "grep -rn railway ."                      defer
run catf    "cat railway-guard.sh"                    defer
run runself "bash test-railway-guard.sh"              defer

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
