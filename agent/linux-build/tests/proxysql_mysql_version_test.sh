#!/usr/bin/env bash
# Test for ProxySQL's MySQL version and caller-token URL in run_agent.sh. ProxySQL announces
# mysql-server_version to clients -- 5.5.30 by default -- and Java clients (DBeaver) then read
# query_cache_size, which MySQL 8 removed: "Unknown system variable 'query_cache_size'". The
# installer now announces the version of the MySQL server behind ProxySQL, read from its greeting.
# And ProxySQL sends its caller credential only over https or to loopback, so the token URL must be
# a loopback one when AuthNull runs on the same machine.
#
#   bash agent/linux-build/tests/proxysql_mysql_version_test.sh
#
# Runs only those functions (extracted from the script), in a temporary directory, with ProxySQL's
# admin interface stubbed. The greeting test needs python3 and is skipped without it. Exits non-zero
# on any failure.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../run_agent.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"; [ -n "${srv:-}" ] && kill "$srv" 2>/dev/null' EXIT
fails=0
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }

fns=""
for f in mysql_targets mysql_handshake_version proxysql_cnf_mysql_version sync_proxysql_mysql_version url_is_loopback; do
  body="$(sed -n "/^$f() {/,/^}/p" "$script" | tr -d '\r')"
  [ -n "$body" ] || { echo "FAIL: $f() not found in run_agent.sh"; exit 1; }
  fns="$fns
$body"
done

# 1. mysql_targets: only the mysql entries of data-source.yaml, "host port", port blank if unset.
cat > "$work/ds.yaml" <<'EOF'
databases:
  - host: pg1
    type: postgres
    port: 5432
    username: a
    password: ENC(x)
  - host: my1
    type: mysql
    port: 3307
    username: b
    password: ENC(y)
  - host: my2
    type: mysql
    username: c
EOF
got="$(bash -c "$fns
mysql_targets '$work/ds.yaml'")"
[ "$got" = "my1 3307
my2 " ] || fail "mysql_targets: [$got]"
printf 'databases:\n' > "$work/empty.yaml"
[ -z "$(bash -c "$fns
mysql_targets '$work/empty.yaml'; mysql_targets '$work/missing.yaml'")" ] || fail "mysql_targets printed something for no mysql entry"

# 2. proxysql_cnf_mysql_version: only server_version in mysql_variables changes.
cat > "$work/proxysql.cnf" <<'EOF'
datadir="/var/lib/proxysql"
mysql_variables=
{
	threads=4
	server_version="5.5.30"
	monitor_enabled=true
}
pgsql_variables =
{
	server_version="16.1"
}
EOF
bash -c "$fns
proxysql_cnf_mysql_version '$work/proxysql.cnf' '8.0.46-0ubuntu0.24.04.6'" || fail "proxysql_cnf_mysql_version failed"
grep -q '^	server_version="8.0.46-0ubuntu0.24.04.6"$' "$work/proxysql.cnf" || fail "mysql server_version not set: $(cat "$work/proxysql.cnf")"
grep -q '^	server_version="16.1"$' "$work/proxysql.cnf" || fail "pgsql server_version was changed"
[ "$(wc -l < "$work/proxysql.cnf")" -eq 11 ] || fail "line count changed"

# 3. sync_proxysql_mysql_version: the version read goes to the admin interface (runtime and disk)
#    and the cnf; a server that cannot be read gives the hand-fix warning and sets nothing.
stubs='print_status() { echo "STATUS: $*"; }
proxysql_admin() { cat >> "$work/admin.sql"; }'
mkdir -p "$work/opt"; cp "$work/ds.yaml" "$work/opt/data-source.yaml"
sed -i 's/server_version="8.0.46-0ubuntu0.24.04.6"/server_version="5.5.30"/' "$work/proxysql.cnf"
out="$(work="$work" PROXYSQL_CNF="$work/proxysql.cnf" bash -c "$fns
$stubs
mysql_handshake_version() { case \"\$1:\$2\" in my1:3307) echo 8.0.46 ;; my2:3306) echo 8.0.39 ;; esac; }
dir='$work/opt' DATA_SOURCE_FILE=data-source.yaml
sync_proxysql_mysql_version" 2>&1)"
grep -q "variable_value='8.0.46' WHERE variable_name='mysql-server_version'" "$work/admin.sql" || fail "version not sent to the admin interface: $(cat "$work/admin.sql" 2>/dev/null)"
grep -q "LOAD MYSQL VARIABLES TO RUNTIME" "$work/admin.sql" && grep -q "SAVE MYSQL VARIABLES TO DISK" "$work/admin.sql" || fail "not loaded to runtime and saved"
grep -q 'server_version="8.0.46"' "$work/proxysql.cnf" || fail "cnf not updated"
case "$out" in *"my2 is 8.0.39"*) ;; *) fail "different versions not reported: [$out]" ;; esac
case "$out" in *"STATUS: ProxySQL announces MySQL 8.0.46"*) ;; *) fail "no status line: [$out]" ;; esac

rm -f "$work/admin.sql"
out="$(work="$work" PROXYSQL_CNF="$work/proxysql.cnf" bash -c "$fns
$stubs
mysql_handshake_version() { :; }
dir='$work/opt' DATA_SOURCE_FILE=data-source.yaml
sync_proxysql_mysql_version" 2>&1)"
[ ! -f "$work/admin.sql" ] || fail "something was sent without a version"
case "$out" in *"query_cache_size"*"mysql-server_version"*) ;; *) fail "no hand-fix warning: [$out]" ;; esac

# 4. url_is_loopback: ProxySQL's own rule -- https anywhere, plain http only to this machine.
for u in http://127.0.0.1:8080/api/v1/x http://localhost/x "http://[::1]:8080/x" "http://[::1]/x" http://127.0.0.1; do
  bash -c "$fns
url_is_loopback '$u'" || fail "not loopback: $u"
done
for u in http://10.0.0.6/api/v1/x https://onprem.example.com/x http://127example.com/x http://127.0.0.1.evil.example/x "http://[::2]:8080/x"; do
  bash -c "$fns
url_is_loopback '$u'" && fail "loopback: $u"
done

# 5. mysql_handshake_version against a fake server: the version from a real greeting; nothing from
#    a server that is not MySQL or a closed port.
if command -v python3 >/dev/null 2>&1; then
  port_file="$work/port"
  python3 - "$port_file" <<'PY' &
import socket, sys, threading
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(5)
open(sys.argv[1], "w").write(str(s.getsockname()[1]))
def serve(c, n):
    if n == 0:
        body = b"\x0a" + b"8.0.46-0ubuntu0.24.04.6\x00" + b"\x01\x00\x00\x00" + b"abcdefgh\x00" + b"\x00" * 40
        c.sendall(len(body).to_bytes(3, "little") + b"\x00" + body)
    else:
        c.sendall(b"SSH-2.0-OpenSSH_9.6\r\n" + b"\x00" * 60)
    threading.Event().wait(10)
n = 0
while n < 2:
    c, _ = s.accept(); threading.Thread(target=serve, args=(c, n), daemon=True).start(); n += 1
threading.Event().wait(10)
PY
  srv=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$port_file" ] && break; sleep 0.2; done
  port="$(cat "$port_file" 2>/dev/null)"
  got="$(bash -c "$fns
mysql_handshake_version 127.0.0.1 $port")"
  [ "$got" = "8.0.46-0ubuntu0.24.04.6" ] || fail "greeting version: [$got]"
  got="$(bash -c "$fns
mysql_handshake_version 127.0.0.1 $port")"
  [ -z "$got" ] || fail "a non-MySQL greeting gave [$got]"
  kill "$srv" 2>/dev/null; srv=""
  got="$(bash -c "$fns
mysql_handshake_version 127.0.0.1 $port")"
  [ -z "$got" ] || fail "a closed port gave [$got]"
else
  echo "skip: greeting test needs python3"
fi

# 6. The install wires it up: the loopback token URL is probed and used, the plain-http warning
#    exists, ProxySQL's journal is read after the start, and add/modify sync the version.
grep -q 'TOKEN_URL="\$LOCAL_TOKEN_URL"' "$script" || fail "the loopback token URL is never chosen"
grep -q 'ProxySQL will NOT send its caller credential' "$script" || fail "no plain-http warning"
grep -q "grep -m 1 -F '\[authnull\] caller credential'" "$script" || fail "ProxySQL's journal is not checked"
[ "$(grep -c '^    sync_proxysql_mysql_version_now' "$script")" -eq 2 ] || fail "add and modify do not sync the MySQL version"

if [ "$fails" -ne 0 ]; then echo "$fails failure(s)"; exit 1; fi
echo "proxysql_mysql_version_test: all passed"
