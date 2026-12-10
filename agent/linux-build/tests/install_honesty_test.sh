#!/usr/bin/env bash
# Tests for what a real on-prem rehearsal (9-10 Dec) hit in run_agent.sh:
#  1. The ProxySQL question took only Enter, Y or y: "yes" skipped ProxySQL silently, and the
#     install "completed successfully" with no proxy.
#  2. ProxySQL's PostgreSQL health check is on by default with a `monitor` login no customer server
#     has: within ~30 s it marks the database offline and every connection fails. The installer
#     turns it off, in the first-start config and through the admin interface.
#  3. "Completed successfully" was printed, exit 0, with db-agent not running; skipping the database
#     step left the agent crash-looping; under set -e a failing command ended the script silently.
#  4. A full PostgreSQL server was apt-installed on the agent host; only the client is useful.
#  5. The guidance said "The agent's role, as a superuser", read as "make the agent a superuser". The
#     agent's login is a dedicated, non-superuser role; PostgreSQL 16 also needs ADMIN OPTION on the
#     agent's groups when they already exist.
#
#   bash agent/linux-build/tests/install_honesty_test.sh
set -u
here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../run_agent.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
fn() { sed -n "/^$1() {/,/^}/p" "$script"; }

# 1. answer_yes: Enter takes the default; y and yes in any case are yes; anything else is no.
f="$(fn answer_yes)"
[ -n "$f" ] || fail "answer_yes() not found"
for a in "" y Y yes YES Yes " yes "; do
  bash -c "$f
answer_yes \"\$1\" yes" _ "$a" || fail "default yes: [$a] not taken as yes"
done
for a in n N no NO nope x; do
  bash -c "$f
answer_yes \"\$1\" yes" _ "$a" && fail "default yes: [$a] taken as yes"
done
bash -c "$f
answer_yes '' no" && fail "default no: Enter taken as yes"
bash -c "$f
answer_yes yes no" || fail "default no: yes not taken as yes"
# The ProxySQL question uses it, with yes as the default, and says so when it skips.
grep -qE 'answer_yes "\$user_input" yes' "$script" || fail "the ProxySQL question does not use answer_yes with default yes"
grep -q 'ProxySQL NOT installed' "$script" || fail "skipping ProxySQL is not said plainly"

# 2. The PostgreSQL health check is turned off: in the first-start config, and at runtime.
f="$(fn proxysql_pgsql_settings_sql)"
[ -n "$f" ] || fail "proxysql_pgsql_settings_sql() not found"
sql="$(bash -c "$f
proxysql_pgsql_settings_sql")"
case "$sql" in *"variable_value='1' WHERE variable_name='pgsql-authentication_method'"*) ;; *) fail "auth method not in: $sql" ;; esac
case "$sql" in *"variable_value='false' WHERE variable_name='pgsql-monitor_enabled'"*) ;; *) fail "monitor not off in: $sql" ;; esac
case "$sql" in *"LOAD PGSQL VARIABLES TO RUNTIME"*"SAVE PGSQL VARIABLES TO DISK"*) ;; *) fail "not loaded and saved: $sql" ;; esac
grep -qE '^[[:space:]]*monitor_enabled[[:space:]]*=[[:space:]]*"?false"?' "$script" || fail "first-start pgsql_variables lack monitor_enabled = false"

# 3a. has_databases: a data-source.yaml with an entry, and without.
f="$(fn has_databases)"
[ -n "$f" ] || fail "has_databases() not found"
printf 'databases:\n  - host: 10.0.0.7\n    port: 5432\n' > "$work/one.yaml"
printf 'databases:\n' > "$work/none.yaml"
bash -c "$f
has_databases '$work/one.yaml'" || fail "an entry not seen"
bash -c "$f
has_databases '$work/none.yaml'" && fail "an empty file seen as having databases"
bash -c "$f
has_databases '$work/missing.yaml'" && fail "a missing file seen as having databases"
# 3b. A failing command under set -e says where it stopped.
pre="$(awk '/^[a-z_]+\(\) \{/ {exit} {print}' "$script")"
out="$(env -u TERM bash -c "$pre
false
echo not-reached" _ install 2>&1)"
case "$out" in *"stopped at line"*) ;; *) fail "a stop under set -e is silent: $out" ;; esac
# 3c. The end of an install checks both services before claiming success.
f="$(fn finish_install)"
[ -n "$f" ] || fail "finish_install() not found"
stub='systemctl() { case "$*" in *"is-active --quiet db-agent"*) return $AGENT;; *"is-active --quiet proxysql"*) return $PROXY;; *) return 0;; esac; }
print_status() { echo "$*"; }'
out="$(AGENT=0 PROXY=0 bash -c "$stub
$f
finish_install yes yes" 2>&1)"; rc=$?
[ $rc -eq 0 ] && case "$out" in *"completed successfully"*) ;; *) false ;; esac || fail "all running: rc $rc, $out"
out="$(AGENT=3 PROXY=0 bash -c "$stub
$f
finish_install yes yes" 2>&1)"; rc=$?
[ $rc -ne 0 ] && case "$out" in *"completed successfully"*) false ;; *"db-agent is not running"*) ;; *) false ;; esac || fail "agent down: rc $rc, $out"
out="$(AGENT=0 PROXY=3 bash -c "$stub
$f
finish_install yes yes" 2>&1)"; rc=$?
[ $rc -ne 0 ] && case "$out" in *"proxysql is not running"*) ;; *) false ;; esac || fail "proxysql down: rc $rc, $out"
out="$(AGENT=3 PROXY=3 bash -c "$stub
$f
finish_install no no" 2>&1)"; rc=$?
[ $rc -eq 0 ] && case "$out" in *"completed successfully"*) false ;; *"run_agent.sh add"*) ;; *) false ;; esac || fail "no database, no proxy: rc $rc, $out"

# 3d. add/modify/delete: "restarted" only when the agent runs again; none left: stopped, not restarted.
f="$(fn has_databases; fn restart_agent_checked)"
[ -n "$f" ] || fail "restart_agent_checked() not found"
stub='sudo() { "$@"; }; sleep() { :; }; systemctl() { echo "systemctl $*" >> "$LOG"; case "$*" in *"is-active --quiet db-agent"*) return $AGENT;; *) return 0;; esac; }
print_error() { echo "ERROR: $*"; exit 1; }'
mkdir -p "$work/agent" && printf 'databases:\n  - host: 10.0.0.7\n' > "$work/agent/data-source.yaml"
out="$(AGENT=0 LOG="$work/log1" bash -c "dir=$work/agent DATA_SOURCE_FILE=data-source.yaml; $stub
$f
restart_agent_checked" 2>&1)"; rc=$?
[ $rc -eq 0 ] && case "$out" in *"restarted and running"*) ;; *) false ;; esac || fail "restart, running: rc $rc, $out"
out="$(AGENT=3 LOG="$work/log2" bash -c "dir=$work/agent DATA_SOURCE_FILE=data-source.yaml; $stub
$f
restart_agent_checked" 2>&1)"; rc=$?
[ $rc -ne 0 ] && case "$out" in *"restarted and running"*) false ;; *"not running after the restart"*) ;; *) false ;; esac || fail "restart, died: rc $rc, $out"
printf 'databases:\n' > "$work/agent/data-source.yaml"
out="$(AGENT=0 LOG="$work/log3" bash -c "dir=$work/agent DATA_SOURCE_FILE=data-source.yaml; $stub
$f
restart_agent_checked" 2>&1)"; rc=$?
[ $rc -eq 0 ] && grep -q "stop db-agent" "$work/log3" && ! grep -q "restart db-agent" "$work/log3" || fail "none left: rc $rc, $out, $(cat "$work/log3" 2>/dev/null)"

# 4. Only the PostgreSQL client is installed on the agent host.
pkgs="$(sed -n '/^PACKAGES=(/,/^)/p' "$script")"
case "$pkgs" in *postgresql-client*) ;; *) fail "no postgresql-client in: $pkgs" ;; esac
echo "$pkgs" | grep -qE '^[[:space:]]*postgresql(-contrib)?[[:space:]]*$' && fail "a PostgreSQL server is still installed: $pkgs"

# 5. The guidance: a dedicated, non-superuser login; PG16 ADMIN OPTION on the agent's groups.
f="$(sed -n '/^proxy_source_ip() {/,/^}/p; /^print_hba_guidance() {/,/^}/p' "$script")"
out="$(bash -c "$f"'
print_hba_guidance 127.0.0.1 authnull_agent')"
case "$out" in *"The agent's role, as a superuser"*) fail "still says 'The agent's role, as a superuser'" ;; esac
case "$out" in *"NOT a superuser"*) ;; *) fail "does not say the agent's login is not a superuser" ;; esac
case "$out" in *'GRANT authnull_managed, authnull_backend_roles TO "authnull_agent" WITH ADMIN OPTION;'*) ;; *) fail "no PG16 grant on the agent's groups" ;; esac
case "$out" in *"break-glass"*) ;; *) fail "does not say to keep superusers out of AuthNull" ;; esac

if [ "$fails" -ne 0 ]; then echo "$fails failure(s)"; exit 1; fi
echo ok
