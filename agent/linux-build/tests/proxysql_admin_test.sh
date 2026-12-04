#!/usr/bin/env bash
# Test for ProxySQL's admin login in run_agent.sh: the installer gives ProxySQL the admin user and
# password from db.env (the ones the agent signs in with) and keeps the admin interfaces on this
# machine, instead of leaving admin:admin on every address -- which let anyone who reached port 6032
# read every managed database password, and kept the agent out.
#
#   bash agent/linux-build/tests/proxysql_admin_test.sh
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
for f in proxysql_admin_secret_ok proxysql_admin_cnf proxysql_admin_sql; do
  body="$(sed -n "/^$f() {/,/^}/p" "$script")"
  [ -n "$body" ] || { echo "FAIL: $f() not found in run_agent.sh"; exit 1; }
  fns="$fns
$body"
done
run() { bash -c "$fns
$1" 2>&1; }

# 1. Only a real secret is accepted: what the console generates, nothing that could become SQL or
#    config syntax, never the default.
good="Zq7mK2pX9vL4tR8nW3cY6bH1dF5gJ0sA"
for s in "$good" "agent_admin-01x9Kp2mQ7vL3tR8"; do
  run "proxysql_admin_secret_ok '$s'" >/dev/null || fail "refused a good value: $s"
done
for s in "" "admin" "short1" "has'quote1234567890" "has space 1234567890" "semi;colon1234567890" 'dollar$1234567890ab' "colon:in:it1234567890"; do
  bash -c "$fns
proxysql_admin_secret_ok \"\$1\"" _ "$s" >/dev/null 2>&1 && fail "accepted a bad value: [$s]"
done

# 2. The config file: the admin section gets the login and loopback interfaces; nothing else moves
#    (the client ports stay open to the network); a second run changes nothing more.
cat > "$work/proxysql.cnf" <<'EOF'
datadir="/var/lib/proxysql"

admin_variables=
{
	admin_credentials="admin:admin"
#	mysql_ifaces="127.0.0.1:6032;/tmp/proxysql_admin.sock"
	mysql_ifaces="0.0.0.0:6032"
#	refresh_interval=2000
}

mysql_variables=
{
	interfaces="0.0.0.0:6033"
	threads=4
}

pgsql_variables=
{
	interfaces="0.0.0.0:6133"
}
EOF
for i in 1 2; do
  run "proxysql_admin_cnf '$work/proxysql.cnf' agent_admin '$good'" >/dev/null || fail "proxysql_admin_cnf failed (run $i)"
done
admin="$(awk '/^admin_variables/,/^}/' "$work/proxysql.cnf")"
grep -qx "	admin_credentials=\"agent_admin:$good\"" <<<"$admin" || fail "admin_credentials not set: $admin"
grep -qx '	mysql_ifaces="127.0.0.1:6032"' <<<"$admin" || fail "mysql_ifaces not on loopback: $admin"
grep -qx '	pgsql_ifaces="127.0.0.1:6132"' <<<"$admin" || fail "pgsql_ifaces not on loopback: $admin"
[ "$(grep -c 'admin_credentials=' "$work/proxysql.cnf")" = 1 ] || fail "admin_credentials duplicated"
[ "$(grep -c '^	pgsql_ifaces=' "$work/proxysql.cnf")" = 1 ] || fail "pgsql_ifaces duplicated"
grep -q 'admin:admin' "$work/proxysql.cnf" && fail "the default login is still there"
grep -qx '#	mysql_ifaces="127.0.0.1:6032;/tmp/proxysql_admin.sock"' "$work/proxysql.cnf" || fail "a comment was changed"
grep -qx '	interfaces="0.0.0.0:6033"' "$work/proxysql.cnf" || fail "the MySQL client port moved"
grep -qx '	interfaces="0.0.0.0:6133"' "$work/proxysql.cnf" || fail "the PostgreSQL client port moved"

# A file with no admin section gets one.
printf 'datadir="/var/lib/proxysql"\n' > "$work/bare.cnf"
run "proxysql_admin_cnf '$work/bare.cnf' agent_admin '$good'" >/dev/null || fail "bare file failed"
grep -q "admin_credentials=\"agent_admin:$good\"" "$work/bare.cnf" || fail "no admin section added: $(cat "$work/bare.cnf")"

# 3. The running ProxySQL (whose saved state outlives the file on a re-install): the same values,
#    then loaded and saved.
sql="$(run "proxysql_admin_sql agent_admin '$good'")"
for want in "variable_name='admin-admin_credentials'" "'agent_admin:$good'" \
            "'127.0.0.1:6032'" "variable_name='admin-mysql_ifaces'" \
            "'127.0.0.1:6132'" "variable_name='admin-pgsql_ifaces'" \
            "LOAD ADMIN VARIABLES TO RUNTIME" "SAVE ADMIN VARIABLES TO DISK"; do
  case "$sql" in *"$want"*) ;; *) fail "admin SQL lacks $want: $sql" ;; esac
done

[ "$fails" -eq 0 ] && echo "proxysql_admin_test: all passed" || { echo "$fails failure(s)"; exit 1; }
