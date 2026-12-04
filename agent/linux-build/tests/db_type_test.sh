#!/usr/bin/env bash
# Test for the database type in run_agent.sh: a target is PostgreSQL or MySQL, each with its own
# default port and its own setup printed for the database server, and an entry is found by host AND
# type -- one server can run both engines (data-source.yaml then has two entries with one host).
#
#   bash agent/linux-build/tests/db_type_test.sh
#
# Runs only those functions (extracted from the script), in a temporary directory. Exits non-zero
# on any failure.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../run_agent.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }

fns=""
for f in proxy_source_ip normalize_db_type default_db_port print_hba_guidance print_mysql_guidance db_entry_edit \
         print_db_guidance db_entry_exists remove_db_entry; do
  body="$(sed -n "/^$f() {/,/^}/p" "$script")"
  [ -n "$body" ] || { echo "FAIL: $f() not found in run_agent.sh"; exit 1; }
  fns="$fns
$body"
done
run() { bash -c "$fns
$1" 2>&1; }

# 1. Type: the agent's spellings (database-agent engine.go), lower-cased; blank is PostgreSQL;
#    anything else is refused.
for pair in ":postgres" "postgres:postgres" "PostgreSQL:postgres" "pg:postgres" " Postgres :postgres" \
            "mysql:mysql" "MySQL:mysql" "mariadb:mysql"; do
  in="${pair%:*}" want="${pair##*:}"
  got="$(run "normalize_db_type '$in'")" || fail "refused [$in]"
  [ "$got" = "$want" ] || fail "[$in] -> [$got], want $want"
done
for bad in oracle mssql "my sql"; do
  run "normalize_db_type '$bad'" >/dev/null && fail "accepted [$bad]"
done
[ "$(run "default_db_port postgres")" = 5432 ] || fail "postgres port"
[ "$(run "default_db_port mysql")" = 3306 ] || fail "mysql port"

# 2. PostgreSQL setup: the agent's own line before the rejects, the pg_hba lines, the role and
#    grants it needs (PostgreSQL 16 needs ADMIN OPTION on the roles it hands out), and the
#    pg_hba_file_rules grants in every database it connects to.
out="$(run "print_db_guidance postgres 127.0.0.1 authnull_agent")"
for want in 'host  all  authnull_agent  127.0.0.1/32  scram-sha-256' \
            '+authnull_managed  127.0.0.1/32  scram-sha-256' '+authnull_managed  0.0.0.0/0  reject' \
            'CREATEROLE' 'WITH ADMIN OPTION' 'WITH GRANT OPTION' 'ALTER DEFAULT PRIVILEGES' \
            'GRANT SELECT ON pg_hba_file_rules TO "authnull_agent";' 'postgres database'; do
  case "$out" in *"$want"*) ;; *) fail "postgres setup lacks [$want]" ;; esac
done
agent_line="$(grep -n 'authnull_agent  127.0.0.1/32' <<<"$out" | cut -d: -f1)"
reject_line="$(grep -n '0.0.0.0/0  reject' <<<"$out" | cut -d: -f1)"
[ -n "$agent_line" ] && [ -n "$reject_line" ] && [ "$agent_line" -lt "$reject_line" ] || fail "agent line not above the rejects"
case "$out" in *"mysql.*"*) fail "postgres setup shows MySQL grants" ;; esac

# 3. MySQL setup: the account at this machine's address and the grants database-agent documents;
#    no pg_hba.
out="$(run "print_db_guidance mysql 127.0.0.1 authnull_agent")"
for want in "CREATE USER 'authnull_agent'@'127.0.0.1'" \
            "GRANT CREATE USER, PROCESS, CONNECTION_ADMIN ON *.* TO 'authnull_agent'@'127.0.0.1';" \
            "GRANT SELECT ON mysql.* TO 'authnull_agent'@'127.0.0.1';" "WITH GRANT OPTION"; do
  case "$out" in *"$want"*) ;; *) fail "mysql setup lacks [$want]" ;; esac
done
case "$out" in *pg_hba*) fail "mysql setup mentions pg_hba" ;; esac

# 4. One host, two engines: each entry is found and removed by host and type, the other kept.
cat > "$work/ds.yaml" <<'EOF'
databases:
  - host: 10.0.0.5
    type: postgres
    port: 5432
    username: authnull_agent
    password: ENC(pg)
  - host: 10.0.0.5
    type: mysql
    port: 3306
    username: authnull_agent
    password: ENC(my)
  - host: 10.0.0.6
    type: postgres
    port: 5432
    username: authnull_agent
    password: ENC(other)
EOF
run "db_entry_exists '$work/ds.yaml' 10.0.0.5 mysql" >/dev/null || fail "mysql entry not found"
run "db_entry_exists '$work/ds.yaml' 10.0.0.6 mysql" >/dev/null && fail "found a mysql entry on .6"
run "db_entry_exists '$work/ds.yaml' 10.0.0.50 postgres" >/dev/null && fail "10.0.0.50 matched 10.0.0.5"
run "remove_db_entry '$work/ds.yaml' 10.0.0.5 mysql" >/dev/null || fail "remove failed"
grep -q 'ENC(my)' "$work/ds.yaml" && fail "mysql entry still there"
grep -q 'ENC(pg)' "$work/ds.yaml" || fail "the postgres entry on the same host was removed"
grep -q 'ENC(other)' "$work/ds.yaml" || fail "another host's entry was removed"
[ "$(grep -c '^  - host:' "$work/ds.yaml")" = 2 ] || fail "entries left: $(cat "$work/ds.yaml")"
# An entry written without a type is PostgreSQL.
printf 'databases:\n  - host: 10.0.0.7\n    port: 5432\n    username: u\n    password: ENC(x)\n' > "$work/old.yaml"
run "db_entry_exists '$work/old.yaml' 10.0.0.7 postgres" >/dev/null || fail "untyped entry is not postgres"
run "remove_db_entry '$work/old.yaml' 10.0.0.7 postgres" >/dev/null || fail "untyped remove failed"
grep -q '10.0.0.7' "$work/old.yaml" && fail "untyped entry still there"

[ "$fails" -eq 0 ] && echo "db_type_test: all passed" || { echo "$fails failure(s)"; exit 1; }
