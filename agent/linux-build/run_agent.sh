#!/bin/bash

# Exit on any error -- and say where: a silent stop half-way left installs looking finished.
set -e
trap 'echo -e "\033[0;31mERROR: the installer stopped at line $LINENO (exit $?). Fix the cause and run it again.\033[0m" >&2' ERR
ACTION="$1" # add or delete or modify

if [ -z "$ACTION" ]; then
    echo "Usage: $0 {install|add|delete|modify|update|uninstall}"
    exit 1
fi


BLUE='\033[0;34m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
RED='\033[0;31m'
NC='\033[0m'
# Bold only on a terminal: without one (TERM unset -- a pipe, cloud-init, automation) tput fails,
# and under set -e that ended the install on this line.
BOLD=$(tput bold 2>/dev/null || true)
NORMAL=$(tput sgr0 2>/dev/null || true)

# Working directory
dir="/opt/authnull-db-agent"
service_binary="db-agent"
service_name="db-agent.service"
service_src="$dir/$service_name"
service_dst="/etc/systemd/system/$service_name"
env_file="$dir/db.env"
DATA_SOURCE_FILE="data-source.yaml"

# answer_yes ANSWER DEFAULT: whether a yes/no answer is yes -- y or yes in any case; Enter takes
# DEFAULT (yes or no). "yes" used to skip ProxySQL silently, because only Y and y counted.
answer_yes() {
  local a
  a="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | xargs)"
  case "$a" in
    "") [ "$2" = "yes" ] ;;
    y|yes) return 0 ;;
    *) return 1 ;;
  esac
}

# has_databases FILE: whether data-source.yaml lists at least one database. The agent crash-loops
# without one, so it is not started until one is added.
has_databases() {
  [ -f "$1" ] && grep -qE '^[[:space:]]*-[[:space:]]*host:' "$1"
}

# proxysql_pgsql_settings_sql: the Postgres settings a running ProxySQL needs, for its admin interface.
#   - authentication_method 1 (clear text): the AuthNull check runs only on that path.
#   - monitor off: its health check logs in as `monitor`, a login no customer server has, and marks
#     the database offline within ~30 s -- every connection then fails.
proxysql_pgsql_settings_sql() {
  printf "UPDATE global_variables SET variable_value='1' WHERE variable_name='pgsql-authentication_method';\n"
  printf "UPDATE global_variables SET variable_value='false' WHERE variable_name='pgsql-monitor_enabled';\n"
  printf "LOAD PGSQL VARIABLES TO RUNTIME;\nSAVE PGSQL VARIABLES TO DISK;\n"
}

# MYSQL SERVER VERSION. ProxySQL answers MySQL clients itself and announces the version in
# mysql-server_version -- 5.5.30 unless told otherwise. Java clients (DBeaver, anything on
# Connector/J) believe it and read query_cache_size, which MySQL 8 removed: the connection fails
# with "Unknown system variable 'query_cache_size'". So ProxySQL announces the version of the
# MySQL server behind it, read from that server's greeting (no login needed).

# mysql_targets FILE: "host port" for each mysql entry of data-source.yaml, port blank if unset.
mysql_targets() {
  [ -f "$1" ] || return 0
  awk '
    /^[[:space:]]*-[[:space:]]*host:/ { if (t == "mysql") print h, p; h = $NF; t = ""; p = "" }
    /^[[:space:]]*type:/ { t = $2 }
    /^[[:space:]]*port:/ { p = $2 }
    END { if (t == "mysql") print h, p }' "$1"
}

# mysql_handshake_version HOST PORT: the version a MySQL server announces when a client connects:
# after the 4-byte packet header and the protocol byte, up to the first NUL. Only the first 48
# bytes are read -- every greeting is longer, and the server sends nothing more until the client
# answers. Empty when it cannot be read or does not look like a version.
mysql_handshake_version() {
  local v
  v="$(timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/$1" && head -c 48 <&3' "$1" "$2" 2>/dev/null \
        | tail -c +6 | tr '\0' '\n' | head -n 1)"
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+[A-Za-z0-9.+_-]*$ ]] && printf '%s' "$v"
  return 0
}

# proxysql_cnf_mysql_version FILE VERSION: server_version in FILE's mysql_variables section, for a
# first start; a running ProxySQL is told through its admin interface. Everything else is kept.
proxysql_cnf_mysql_version() {
  local file="$1" tmp
  [ -f "$file" ] || return 0
  tmp="$(mktemp "${file}.XXXXXX")" || return 1
  awk -v v="$2" '
    /^[[:space:]]*mysql_variables[[:space:]]*=/ { inmysql = 1 }
    inmysql && /^[[:space:]]*server_version[[:space:]]*=/ { sub(/=.*/, "=\"" v "\"") }
    inmysql && /^[[:space:]]*\}/ { inmysql = 0 }
    { print }' "$file" > "$tmp" || { rm -f "$tmp"; return 1; }
  cat "$tmp" > "$file" && rm -f "$tmp"
}

# sync_proxysql_mysql_version: ProxySQL announces the version of the MySQL server(s) in
# data-source.yaml, through proxysql_admin (defined by the caller) and in /etc/proxysql.cnf.
# Nothing to do without a MySQL entry. With servers of different versions, the first one's is used
# and the difference is shown.
sync_proxysql_mysql_version() {
  local targets h p x v="" from=""
  targets="$(mysql_targets "$dir/$DATA_SOURCE_FILE")"
  [ -n "$targets" ] || return 0
  while read -r h p; do
    [ -n "$h" ] || continue
    x="$(mysql_handshake_version "$h" "${p:-3306}")"
    if [ -z "$x" ]; then
      echo -e "${YELLOW}WARNING: could not read the MySQL version from $h:${p:-3306}.${NC}"
    elif [ -z "$v" ]; then
      v="$x" from="$h"
    elif [ "$x" != "$v" ]; then
      echo -e "${YELLOW}WARNING: MySQL on $h is $x but $from is $v; ProxySQL announces one version ($v).${NC}"
    fi
  done <<< "$targets"
  if [ -z "$v" ]; then
    echo -e "${RED}WARNING: ProxySQL keeps announcing MySQL 5.5.30, so DBeaver and other Java clients fail with \"Unknown system variable 'query_cache_size'\". Set it to your MySQL version on ProxySQL's admin interface: UPDATE global_variables SET variable_value='<version>' WHERE variable_name='mysql-server_version'; LOAD MYSQL VARIABLES TO RUNTIME; SAVE MYSQL VARIABLES TO DISK;${NC}"
    return 0
  fi
  printf "UPDATE global_variables SET variable_value='%s' WHERE variable_name='mysql-server_version';\nLOAD MYSQL VARIABLES TO RUNTIME;\nSAVE MYSQL VARIABLES TO DISK;\n" "$v" \
    | proxysql_admin >/dev/null \
    || { echo -e "${RED}WARNING: could not set ProxySQL's MySQL version to $v.${NC}"; return 0; }
  proxysql_cnf_mysql_version "${PROXYSQL_CNF:-/etc/proxysql.cnf}" "$v" \
    || echo -e "${YELLOW}WARNING: could not write server_version to /etc/proxysql.cnf (the running ProxySQL has it).${NC}"
  print_status "ProxySQL announces MySQL $v to clients (the version of $from)."
}

# sync_proxysql_mysql_version_now: the same after add or modify, when ProxySQL runs on this machine,
# signed in to its admin interface with db.env's login.
sync_proxysql_mysql_version_now() {
  [ -n "$(mysql_targets "$dir/$DATA_SOURCE_FILE")" ] || return 0
  systemctl is-active --quiet proxysql || return 0
  if [ -f "$env_file" ]; then set -a; source "$env_file"; set +a; fi
  if [ -z "${PROXYSQL_ADMIN_USER:-}" ] || [ -z "${PROXYSQL_ADMIN_PASSWORD:-}" ]; then
    echo -e "${YELLOW}WARNING: db.env has no ProxySQL admin login; ProxySQL's MySQL version was not checked.${NC}"
    return 0
  fi
  proxysql_admin() { MYSQL_PWD="$PROXYSQL_ADMIN_PASSWORD" mysql -u "$PROXYSQL_ADMIN_USER" -h 127.0.0.1 -P 6032 --ssl-mode=DISABLED -N "$@"; }
  sync_proxysql_mysql_version
}

# CALLER TOKEN URL. ProxySQL sends its caller credential only over https://, or plain http:// to
# this machine itself: it refuses to send connection tokens unencrypted across a network, and says
# so only in its journal ("caller credential not used: token_url is plain http:// to another
# machine"). It does not know that the machine's own address is local, so on an on-prem monolith
# the token URL must be authnull-service's loopback port, as the auth URL is authn-service's.
LOCAL_TOKEN_URL="http://127.0.0.1:8080/api/v1/database/proxy/token"

# url_is_loopback URL: whether URL's host is this machine by name (127.x, localhost, [::1]).
url_is_loopback() {
  local host="${1#*://}"
  host="${host%%/*}"
  if [[ "$host" == \[* ]]; then host="${host%%]*}]"; else host="${host%%:*}"; fi
  [[ "$host" =~ ^127\.[0-9]+\.[0-9]+\.[0-9]+$ || "$host" == "localhost" || "$host" == "[::1]" ]]
}

# finish_install HAS_DATABASES PROXYSQL_INSTALLED: the end of an install says what is true. Success
# only when what should run is running; otherwise what is wrong and what to do, exit 1. With no
# database yet the agent is not running by design: say how to add one.
finish_install() {
  local bad=0
  if [ "$1" = "yes" ]; then
    if ! systemctl is-active --quiet db-agent; then
      echo -e "${RED}ERROR: db-agent is not running. See: sudo tail -n 50 /var/log/authnull-db-agent.log${NC}"
      bad=1
    fi
  else
    echo -e "${YELLOW}No database configured: the agent is installed but not started. Add one with: sudo ./run_agent.sh add${NC}"
  fi
  if [ "$2" = "yes" ]; then
    if ! systemctl is-active --quiet proxysql; then
      echo -e "${RED}ERROR: proxysql is not running. See: sudo journalctl -u proxysql -n 50${NC}"
      bad=1
    fi
  else
    echo -e "${YELLOW}ProxySQL NOT installed: database logins do not go through AuthNull until it is. Run the installer again and press Enter at the ProxySQL question.${NC}"
  fi
  if [ $bad -ne 0 ]; then
    echo -e "${RED}The installation did NOT complete.${NC}"
    return 1
  fi
  if [ "$1" = "yes" ] && [ "$2" = "yes" ]; then
    print_status "Database Agent Installation and Setup completed successfully."
  else
    print_status "Installation finished with the steps above still to do."
  fi
}

# restart_agent_checked: restart the agent after a change and say whether it is really running --
# "restarted successfully" used to be printed after it had died. With no database left (delete), it
# is stopped instead: it would only crash-loop.
restart_agent_checked() {
  if ! has_databases "$dir/$DATA_SOURCE_FILE"; then
    sudo systemctl stop db-agent 2>/dev/null || true
    echo -e "${YELLOW}=> No database left: the agent is stopped. Add one with: sudo ./run_agent.sh add${NC}"
    return 0
  fi
  sudo systemctl restart db-agent || print_error "Failed to restart db-agent service."
  sleep 3
  if systemctl is-active --quiet db-agent; then
    echo -e "${GREEN}=> Agent service restarted and running.${NC}${NORMAL}"
  else
    print_error "db-agent is not running after the restart. See: sudo tail -n 50 /var/log/authnull-db-agent.log"
  fi
}

# Function to print status
print_status() {
    echo -e "${GREEN}[+] $1${NC}"
}

# read_db_env FILE: read the db.env content the console gave, from the terminal, up to an empty line
# (or the end of input), and save it to FILE -- replacing any old copy, readable by root only.
#
# The content is never echoed: it holds the tenant KEY. The old loop echoed it through tee into the
# terminal and the install log, ignored the empty line its own prompt asks for (so it swallowed the
# answers to every later prompt, the database password included, into db.env), and appended to an
# existing db.env on every reinstall.
read_db_env() {
  local file="$1" content="" line
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$line" ] && break
    content+="$line"$'\n'
  done
  ( umask 077; printf '%s' "$content" > "$file" )
  chmod 600 "$file"
  echo "Saved $file ($(grep -c . "$file") line(s); contents not shown)"
}

# authnull_caller_lines: the [authnull] lines for ProxySQL's own credential to authn-service
# (DB-MFA-HARDENING S3), from PROXY_CLIENT_ID / PROXY_CLIENT_SECRET in db.env and TOKEN_URL (see
# CALLER TOKEN URL; the API host's when unset).
# Prints nothing, and says why on stderr, when db.env has no credential or a malformed one:
# ProxySQL then calls authn-service without one, which works only until authn-service is set to
# require caller credentials (AUTHN_REQUIRE_CALLER_AUTH). The secret is never echoed.
authnull_caller_lines() {
  if [ -z "${PROXY_CLIENT_ID:-}" ] && [ -z "${PROXY_CLIENT_SECRET:-}" ]; then
    echo "WARNING: db.env has no PROXY_CLIENT_ID / PROXY_CLIENT_SECRET (a db.env from an older console). ProxySQL will call authn-service without a caller credential; download a fresh db.env before authn-service requires one." >&2
    return 0
  fi
  if ! [[ "${PROXY_CLIENT_ID:-}" =~ ^dpc-[0-9]+-[0-9a-f]+$ ]] || ! [[ "${PROXY_CLIENT_SECRET:-}" =~ ^dps_[A-Za-z0-9_-]+$ ]]; then
    echo "WARNING: PROXY_CLIENT_ID / PROXY_CLIENT_SECRET in db.env are malformed; not written. Download a fresh db.env." >&2
    return 0
  fi
  printf '    client_id = "%s"\n    client_secret = "%s"\n    token_url = "%s"\n' \
    "$PROXY_CLIENT_ID" "$PROXY_CLIENT_SECRET" "${TOKEN_URL:-${API%/}/api/v1/database/proxy/token}"
}

# proxy_source_ip HOST: the address this machine -- the proxy -- uses to reach HOST, which is
# what the database server sees ProxySQL connect from. Empty when it cannot be worked out.
# PROXYSQL ADMIN. The admin interface holds every managed database password, so it must never keep
# the admin:admin it is built with, nor listen beyond this machine. The console puts a generated
# login in db.env (PROXYSQL_ADMIN_USER / PROXYSQL_ADMIN_PASSWORD), which the agent signs in with;
# ProxySQL is given the same one, in /etc/proxysql.cnf for a first start and through the admin
# interface for a running ProxySQL (its saved state outlives the file on a re-install).

# proxysql_admin_secret_ok VALUE: letters, digits, '_' and '-', at least 12 of them, and not the
# default -- nothing that could become SQL or config syntax.
proxysql_admin_secret_ok() {
  local v="$1"
  [[ "$v" =~ ^[A-Za-z0-9_-]{12,}$ ]] || return 1
  [ "$v" != "admin" ] || return 1
}

# proxysql_admin_cnf FILE USER PASSWORD: the admin section of FILE gets this login and admin
# interfaces on 127.0.0.1 (MySQL 6032, PostgreSQL 6132); comments and every other section are kept.
# A file without an admin section gets one.
proxysql_admin_cnf() {
  local file="$1" user="$2" pass="$3" tmp
  tmp="$(mktemp "${file}.XXXXXX")" || return 1
  if grep -qE '^[[:space:]]*admin_variables[[:space:]]*=' "$file"; then
    awk -v cred="$user:$pass" '
      /^[[:space:]]*admin_variables[[:space:]]*=/ { inadmin = 1 }
      inadmin && /^[[:space:]]*(admin_credentials|mysql_ifaces|pgsql_ifaces)[[:space:]]*=/ { next }
      inadmin && /^[[:space:]]*\{/ && !done {
        print
        print "\tadmin_credentials=\"" cred "\""
        print "\tmysql_ifaces=\"127.0.0.1:6032\""
        print "\tpgsql_ifaces=\"127.0.0.1:6132\""
        done = 1; next
      }
      inadmin && /^[[:space:]]*\}/ { inadmin = 0 }
      { print }' "$file" > "$tmp" || { rm -f "$tmp"; return 1; }
  else
    { cat "$file"; printf '\nadmin_variables=\n{\n\tadmin_credentials="%s:%s"\n\tmysql_ifaces="127.0.0.1:6032"\n\tpgsql_ifaces="127.0.0.1:6132"\n}\n' "$user" "$pass"; } > "$tmp" \
      || { rm -f "$tmp"; return 1; }
  fi
  cat "$tmp" > "$file" && rm -f "$tmp"
}

# proxysql_admin_sql USER PASSWORD: the statements that give a running ProxySQL the same login and
# interfaces, and keep them across restarts.
proxysql_admin_sql() {
  local user="$1" pass="$2"
  printf "UPDATE global_variables SET variable_value='%s:%s' WHERE variable_name='admin-admin_credentials';\n" "$user" "$pass"
  printf "UPDATE global_variables SET variable_value='127.0.0.1:6032' WHERE variable_name='admin-mysql_ifaces';\n"
  printf "UPDATE global_variables SET variable_value='127.0.0.1:6132' WHERE variable_name='admin-pgsql_ifaces';\n"
  printf "LOAD ADMIN VARIABLES TO RUNTIME;\nSAVE ADMIN VARIABLES TO DISK;\n"
}

proxy_source_ip() {
  local target="$1" ip=""
  # A name: resolve it first, ip route wants an address.
  if ! [[ "$target" =~ ^[0-9.]+$ || "$target" == *:* ]]; then
    target="$(getent ahosts "$target" 2>/dev/null | awk 'NR==1 {print $1}')"
  fi
  [ -n "$target" ] || return 0
  ip="$(ip route get "$target" 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}')"
  printf '%s' "$ip"
}

# normalize_db_type INPUT: the target's engine as data-source.yaml writes it -- postgres or mysql,
# from the spellings database-agent accepts (engine.go); blank is postgres. Fails on anything else.
normalize_db_type() {
  local t
  t="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | xargs)"
  case "$t" in
    ""|postgres|postgresql|pg) echo postgres ;;
    mysql|mariadb) echo mysql ;;
    *) return 1 ;;
  esac
}

# default_db_port TYPE
default_db_port() {
  case "$1" in
    mysql) echo 3306 ;;
    *) echo 5432 ;;
  esac
}

# print_hba_guidance HOST USER: what a PostgreSQL server needs. pg_hba.conf: the agent (USER) may log
# in from this machine, and only this proxy may log in as the roles AuthNull manages
# (DB-MFA-HARDENING S1; the agent puts every managed role in authnull_managed). Then the role and
# grants the agent needs, including those that let it check pg_hba every sync.
print_hba_guidance() {
  local host="$1" user="$2" proxy mask="/32" addr
  proxy="$(proxy_source_ip "$host")"
  [[ "$proxy" == *:* ]] && mask="/128"
  addr="${proxy:-<proxy IP>}${proxy:+$mask}"
  echo
  echo "On the database server ($host), put these lines at the TOP of pg_hba.conf (first match wins),"
  echo "then reload Postgres (SELECT pg_reload_conf();). Without them, anyone who reaches the database"
  echo "directly can try to log in as a managed role and skip MFA:"
  echo
  echo "    host  all  $user  $addr  scram-sha-256"
  echo "    host  all  +authnull_managed  $addr  scram-sha-256"
  echo "    host  all  +authnull_managed  0.0.0.0/0  reject"
  echo "    host  all  +authnull_managed  ::/0  reject"
  echo
  echo "The agent's own login: a dedicated role, NOT a superuser. Create it as a superuser (for example"
  echo "postgres), before running this installer; skip the CREATE if it exists. AuthNull never rotates or"
  echo "reveals it. Keep your superusers as break-glass accounts outside AuthNull, and never put a"
  echo "superuser in a policy: superusers bypass the grants AuthNull sets."
  echo
  echo "    CREATE ROLE \"$user\" LOGIN CREATEROLE PASSWORD '<the password you entered>';"
  echo "    -- PostgreSQL 16 and later: CREATEROLE alone no longer lets it hand out existing roles."
  echo "    -- For each role your policies or apps use (e.g. a read-only or an app role):"
  echo "    GRANT <role> TO \"$user\" WITH ADMIN OPTION;"
  echo "    -- And only if these already exist (an earlier install, or created by hand) -- otherwise"
  echo "    -- policies are not enforced in the database:"
  echo "    GRANT authnull_managed, authnull_backend_roles TO \"$user\" WITH ADMIN OPTION;"
  echo
  echo "In each database whose access the console manages, for each schema (here public):"
  echo
  echo "    GRANT ALL ON ALL TABLES IN SCHEMA public TO \"$user\" WITH GRANT OPTION;"
  echo "    GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO \"$user\" WITH GRANT OPTION;"
  echo "    ALTER DEFAULT PRIVILEGES FOR ROLE <table owner> IN SCHEMA public"
  echo "      GRANT ALL ON TABLES TO \"$user\" WITH GRANT OPTION;"
  echo
  echo "So the agent can check pg_hba every sync and report it in the console, run these in the"
  echo "postgres database and in each managed database:"
  echo
  echo "    GRANT SELECT ON pg_hba_file_rules TO \"$user\";"
  echo "    GRANT EXECUTE ON FUNCTION pg_hba_file_rules() TO \"$user\";"
  echo
}

# print_mysql_guidance HOST USER: the MySQL account the agent (USER) logs in as, at this machine's
# address, with the grants database-agent documents (README, MySQL targets).
print_mysql_guidance() {
  local host="$1" user="$2" agent acct
  agent="$(proxy_source_ip "$host")"
  acct="'$user'@'${agent:-<agent IP>}'"
  echo
  echo "On the MySQL server ($host), as an administrator (skip the CREATE if the account exists):"
  echo
  echo "    CREATE USER $acct IDENTIFIED BY '<the password you entered>';"
  echo "    GRANT CREATE USER, PROCESS, CONNECTION_ADMIN ON *.* TO $acct;"
  echo "    GRANT SELECT ON mysql.* TO $acct;"
  echo "    -- for each database whose access the console manages:"
  echo "    GRANT ALL ON \`<database>\`.* TO $acct WITH GRANT OPTION;"
  echo
  echo "The agent keeps AuthNull's own accounts to this machine's address. Accounts your people use"
  echo "today at '%' can still log in directly; move them to this address once logins go through AuthNull."
  echo
}

# print_db_guidance TYPE HOST USER
print_db_guidance() {
  case "$1" in
    mysql) print_mysql_guidance "$2" "$3" ;;
    *) print_hba_guidance "$2" "$3" ;;
  esac
}

# db_entry_edit FILE HOST TYPE MODE: finds the data-source.yaml entry with this host and type (an
# entry without a type is postgres). MODE check: exit 0 if there is one. MODE remove: print the file
# without it. One server can run both engines, so the host alone does not name an entry.
db_entry_edit() {
  awk -v want_host="$2" -v want_type="$3" -v mode="$4" '
    function flush(   t, m, i) {
      if (n == 0) return
      t = etype
      if (t == "" || t == "pg" || t == "postgresql") t = "postgres"
      if (t == "mariadb") t = "mysql"
      m = (ehost == want_host && t == want_type)
      if (m) found = 1
      if (!(m && mode == "remove")) for (i = 1; i <= n; i++) out[++o] = buf[i]
      n = 0; ehost = ""; etype = ""
    }
    { sub(/\r$/, "") }
    /^[[:space:]]*- host:/ {
      flush(); inent = 1
      v = $0; sub(/^[[:space:]]*- host:[[:space:]]*/, "", v); sub(/[[:space:]]+$/, "", v)
      ehost = v; buf[++n] = $0; next
    }
    inent && /^[[:space:]]+[A-Za-z_]+:/ {
      if ($0 ~ /^[[:space:]]+type:/) {
        v = $0; sub(/^[[:space:]]+type:[[:space:]]*/, "", v); sub(/[[:space:]]+$/, "", v); etype = tolower(v)
      }
      buf[++n] = $0; next
    }
    { flush(); inent = 0; out[++o] = $0 }
    END {
      flush()
      if (mode == "remove") for (i = 1; i <= o; i++) print out[i]
      exit(found ? 0 : 1)
    }' "$1"
}

# db_entry_exists FILE HOST TYPE
db_entry_exists() {
  db_entry_edit "$1" "$2" "$3" check
}

# remove_db_entry FILE HOST TYPE: removes that entry, keeping a .bak; fails if there is none.
remove_db_entry() {
  local file="$1" tmp
  tmp="$(mktemp "$file.XXXXXX")" || return 1
  if db_entry_edit "$file" "$2" "$3" remove > "$tmp"; then
    cp -p "$file" "$file.bak" && cat "$tmp" > "$file"
    rm -f "$tmp"
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# ask_db_type: prompts until the answer is a type normalize_db_type knows; sets db_type.
ask_db_type() {
  local answer
  while true; do
    read -rp "Database type, postgres or mysql [postgres]: " answer
    if db_type="$(normalize_db_type "$answer")"; then
      return 0
    fi
    echo "Unknown type '$answer': enter postgres or mysql."
  done
}

# Function to print error and exit
print_error() {
    echo -e "${RED}[-] ERROR: $1${NC}"
    exit 1
}

#Check Agent running Status 
agent_status() {
    local svc="$1"
    echo "Checking if $svc is already running"
    if pgrep -f "$svc" >/dev/null; then
        echo "Process $svc is running."
        return 0  # success means running
    else 
        echo "Process $svc is not running"
        return 1 # failure means not running 
    fi
}

encrypt_password() {
if [ ! -f "$env_file" ] ; then
    echo "Environment file not found: $env_file"
    exit 1
fi
set -a
source "$env_file"
set +a
if [ -z "$KEY" ] ; then
    echo "KEY not set in $env_file"
    exit 1
fi

  # -A: one line. Without it base64 wraps at 64 columns, so a password of 30-odd characters or
  # more made an ENC(...) value over two lines and data-source.yaml unreadable. The agent decrypts
  # with -a -A too (database-agent utils/http.go).
  echo -n "$1" | openssl enc -aes-256-cbc -a -A -salt \
    -pbkdf2 -iter 100000 \
    -pass pass:"$KEY"
}

add_database() {
echo -e "${GREEN}=> Adding new database configuration...${NC}${NORMAL}"
DATA_SOURCE_FILE="data-source.yaml"

# Ensure YAML file exists
if [ ! -f "$DATA_SOURCE_FILE" ]; then
  echo "Creating data source file: $DATA_SOURCE_FILE"
  echo "databases:" > "$DATA_SOURCE_FILE"
fi

# DB type
ask_db_type

# Host
read -rp "Enter host: " host
host="$(echo "$host" | xargs)"
if db_entry_exists "$DATA_SOURCE_FILE" "$host" "$db_type"; then
  echo "A $db_type database on $host is already configured; use modify to change it."
  exit 1
fi

# Port (default by type)
read -rp "Enter port [$(default_db_port "$db_type")]: " db_port
db_port="$(echo "$db_port" | xargs)"
db_port="${db_port:-$(default_db_port "$db_type")}"

# Username
read -rp "Enter username (the agent's login, e.g. authnull_agent): " username
username="$(echo "$username" | xargs)"

# Password (hidden)
read -rsp "Enter password: " password
echo
read -rsp "Confirm password: " confirm_password
echo

if [ "$password" != "$confirm_password" ]; then
  echo "Passwords do not match"
  exit 1
fi

encrypted_password=$(encrypt_password "$password")

# Append to YAML
cat <<EOF >> "$DATA_SOURCE_FILE"
  - host: $host
    type: $db_type
    port: $db_port
    username: $username
    password: ENC($encrypted_password)
EOF
echo "Database '$host' ($db_type) added successfully"
# Remove Windows-style line endings if present
sed -i 's/\r$//' "$DATA_SOURCE_FILE"
# The encrypted passwords: root only, like db.env.
chmod 600 "$DATA_SOURCE_FILE"
print_db_guidance "$db_type" "$host" "$username"
}
delete_database() {
echo -e "${GREEN}=> Deleting database configuration...${NC}${NORMAL}"
ask_db_type
# Host
read -rp "Enter host: " host
host="$(echo "$host" | xargs)"
if ! remove_db_entry "$DATA_SOURCE_FILE" "$host" "$db_type"; then
  echo "Database not found: $db_type on $host"
  exit 1
fi
echo "Database with host '$host' ($db_type) deleted successfully"
}

modify_database() {
echo -e "${GREEN}=> Modifying database configuration...${NC}${NORMAL}"
ask_db_type
# Host
read -rp "Enter host of the database to modify: " host
host="$(echo "$host" | xargs)"
# Verify entry exists
if ! db_entry_exists "$DATA_SOURCE_FILE" "$host" "$db_type"; then
  echo "Database not found: $db_type on $host"
  exit 1
fi

# New Host
read -rp "Enter new host [$host]: " new_host
new_host="$(echo "$new_host" | xargs)"
new_host="${new_host:-$host}"
read -rp "Enter new port [$(default_db_port "$db_type")]: " port
port="$(echo "$port" | xargs)"
port="${port:-$(default_db_port "$db_type")}"
# New Username
read -rp "Enter new username: " new_username
new_username="$(echo "$new_username" | xargs)"
# New Password (hidden)
read -rsp "Enter new password: " new_password
echo
read -rsp "Confirm new password: " confirm_password
echo
if [ "$new_password" != "$confirm_password" ]; then
  echo "Passwords do not match"
  exit 1
fi
encrypted_password=$(encrypt_password "$new_password")
# Replace the entry: remove it, then append the new one.
remove_db_entry "$DATA_SOURCE_FILE" "$host" "$db_type" || { echo "Could not update $DATA_SOURCE_FILE"; exit 1; }
cat <<EOF >> "$DATA_SOURCE_FILE"
  - host: $new_host
    type: $db_type
    port: $port
    username: $new_username
    password: ENC($encrypted_password)
EOF

chmod 600 "$DATA_SOURCE_FILE"
echo "Database with host '$host' ($db_type) modified successfully"
}


if [ "$ACTION" = "install" ]; then
  echo -e "${GREEN}=> Starting Database Agent Installation...${NC}${NORMAL}"

# Check if running as root or with sudo
if [ "$EUID" -ne 0 ]; then
    echo "This script must be run as root or with sudo."
    exit 1
fi

# Stop the existing agent if running
  echo -e "${YELLOW}=> Checking for existing agent service...${NC}${NORMAL}"
  if agent_status "$service_binary"; then
    echo -e "${YELLOW}=> Stopping existing agent service...${NC}${NORMAL}"
    sudo systemctl stop db-agent.service || echo "Service not running, continuing..."
    # sudo systemctl disable db-agent.service || echo "Service not enabled, continuing..."
    sudo systemctl daemon-reload
  fi
  if [ ! -d "$dir" ]; then
    echo "Directory does not exist. Creating: $dir"
    mkdir -p "$dir"
    cd "$dir" || exit 1
  else
    echo "Directory already exists: $dir"
    cd "$dir" || exit 1
    # echo -e "${YELLOW}=> Cleaning up existing files...${NC}${NORMAL}"    
    # rm -rf ./*    
  fi
  
  echo -e "${GREEN}=> Downloading the agent file...${NC}${NORMAL}"
  wget -O db-agent https://raw.githubusercontent.com/authnull0/database-agent/on-prem/authnull-db-agent

  # Make the agent file executable
  echo -e "${GREEN}\n=> Making script executable...${NC}${NORMAL}"
  chmod +x db-agent
  echo -e "${GREEN}=> Done\n${NC}${NORMAL}"
  # Prompt user to input content for db.env
  echo -e "${GREEN}Please enter the content for the db.env file. End with an empty line or Ctrl+D:${NC}${NORMAL}"

  read_db_env db.env

#   # Prompt for host
#   echo -en "${BOLD}${YELLOW}=> Enter host${BLUE}: ${NORMAL}${NC}"
#   read -r host
#   host="$(echo "$host" | xargs)"
#   echo "DB_HOST=$host" | tee -a db.env

#   # Prompt for username
#   echo -en "${BOLD}${YELLOW}=> Enter username${BLUE}: ${NORMAL}${NC}"
#   read -r username
#   username="$(echo "$username" | xargs)"
#   echo "DB_USER=$username" | tee -a db.env
#   # Prompt for password (hidden input)
# echo -en "${BOLD}${YELLOW}=> Enter password${BLUE}: ${NORMAL}${NC}"
# read -s password
# echo

# Remove existing entry if present (optional but recommended)
#sed -i '/^DB_PASSWORD=/d' db.env 2>/dev/null
# # Write password silently
# printf 'DB_PASSWORD=%s\n' "$password" >> db.env

# Remove Windows-style line endings if present
sed -i 's/\r$//' "$env_file"

# Download the service file
  echo -e "${GREEN}=> Downloading the service file...${NC}${NORMAL}"
  wget https://raw.githubusercontent.com/authnull0/windows-endpoint/on-prem/agent/linux-build/db-agent.service
  
# Check if /etc/systemd/system is writable
if [ -w /etc/systemd/system ]; then
    echo "/etc/systemd/system is writable"
    sudo mv db-agent.service /etc/systemd/system/
    echo "Service file moved to /etc/systemd/system/db-agent.service"
    sudo chmod 644 /etc/systemd/system/db-agent.service
else
    echo "/etc/systemd/system is NOT writable"
    # Create symlink
    if [ ! -L "$service_dst" ]; then
        sudo ln -s "$service_src" "$service_dst"
        echo "Symlink created: $service_dst → $service_src"
        sudo chmod 644 "$service_dst"
    else
        echo "Symlink already exists"
    fi
fi
echo -e "${GREEN}=> Service file setup completed.${NC}${NORMAL}"
echo " Do you want to input database configurations now? (Enter or y to proceed, n to skip):"
read -r db_input
if answer_yes "$db_input" yes; then
    # One agent serves any number of servers, PostgreSQL and MySQL alike.
    while true; do
        add_database
        read -rp "Add another database (another server, or the other engine on the same one)? (y/N): " more
        answer_yes "$more" no || break
    done
else
    echo "Skipping database configuration input."
fi

# Enable systemd service for the agent. With no database it would only crash-loop: enable it, and
# start it once one is added (run_agent.sh add).
sudo systemctl daemon-reload
sudo systemctl enable db-agent
if has_databases "$dir/$DATA_SOURCE_FILE"; then
    have_dbs=yes
    echo -e "${GREEN}=> Starting the agent service...${NC}${NORMAL}"
    sudo systemctl start db-agent
else
    have_dbs=no
    echo -e "${YELLOW}=> No database configured: the agent is not started. Add one later with: sudo ./run_agent.sh add${NC}"
fi

# # Verify if the agent service is running
# if agent_status "$service_binary"; then
#     echo -e "${GREEN}=> Agent service is running successfully.${NC}${NORMAL}"
# else
#     echo -e "${RED}=> ERROR: Agent service failed to start.${NC}${NORMAL}"
#     exit 1
# fi
cd -

# BEGIN PROXYSQL INSTALLATION
echo -e "${GREEN}=> Starting ProxySQL Installation...${NC}${NORMAL}"
echo "Install ProxySQL now? It is how database logins reach AuthNull; it is built from source (15-40 min)."
echo "Press Enter (or y) to install, n to skip only if this machine already has it:"
read -r user_input
proxysql_done=no
if answer_yes "$user_input" yes; then
proxysql_done=yes
# Update package list
# print_status "Updating package list..."
# apt-get update -y || print_error "Failed to update package list."

print_status "Installing dependencies..."

# apt-get update -y && \
# apt-get install -y \
#     build-essential \
#     automake \
#     cmake \
#     make \
#     git \
#     pkg-config \
#     bzip2 \
#     patch \
#     libtool \
#     uuid-dev \
#     zlib1g-dev \
#     libevent-dev \
#     libjemalloc-dev \
#     libssl-dev \
#     libgnutls28-dev \
#     libicu-dev \
#     nlohmann-json3-dev \
#     default-libmysqlclient-dev \
#     mysql-client-core-8.0 \
#     postgresql \
#     postgresql-contrib \
#     || print_error "Failed to install dependencies."

PACKAGES=(
  build-essential
  automake
  cmake
  make
  git
  pkg-config
  bzip2
  patch
  libtool
  uuid-dev
  zlib1g-dev
  libevent-dev
  libjemalloc-dev
  libssl-dev
  libgnutls28-dev
  libicu-dev
  nlohmann-json3-dev
  default-libmysqlclient-dev
  mysql-client-core-8.0
  postgresql-client
)

MISSING_PKGS=()

for pkg in "${PACKAGES[@]}"; do
    if ! dpkg -s "$pkg" >/dev/null 2>&1; then
        MISSING_PKGS+=("$pkg")
    fi
done

if [ "${#MISSING_PKGS[@]}" -eq 0 ]; then
    echo "All dependencies are already installed"
else
    echo "Installing missing packages: ${MISSING_PKGS[*]}"
    apt-get update -y && \
    apt-get install -y "${MISSING_PKGS[@]}" \
        || print_error "Failed to install dependencies."
fi

# check if proxysql service is already running
if agent_status proxysql; then
    print_status "ProxySQL service is already running"
    echo "Stopping existing ProxySQL service..."
    sudo systemctl stop proxysql || print_error "Failed to stop existing ProxySQL service."
    sudo systemctl disable proxysql || print_error "Failed to disable existing ProxySQL service."
else
    print_status "ProxySQL service is not running. Proceeding with configuration."
fi
# Clone ProxySQL repository
print_status "Cloning ProxySQL repository..."
if [ -d "proxysql-v3-alpha" ]; then
    print_status "Directory proxysql-v3-alpha already exists, fetching latest changes..."
    cd proxysql-v3-alpha
    # fetch, not pull: a pull here updated whichever branch was checked out before the checkout
    # below, so a re-install built a stale local copy of on-prem. The reset below pins the build
    # to origin/on-prem.
    git fetch origin || print_error "Failed to fetch latest changes from repository."
else
    git clone https://github.com/authnull0/proxysql-v3-alpha.git || print_error "Failed to clone repository."
    cd proxysql-v3-alpha
fi

# Checkout the on-prem branch
#
# NOT authsql-postgres, which this used to build. That branch is behind on every change the
# on-premise deployment needs:
#
#   * CURLOPT_TIMEOUT is still 30s, which aborts the request BEFORE a user can answer the push
#     (the challenge TTL is 60s), so every MFA-gated login fails;
#   * the [authnull] settings can only come from proxysql.cnf, not AUTHNULL_API_URL /
#     AUTHNULL_ORG_ID / AUTHNULL_TENANT_ID in the environment;
#   * and it predates "removed wallet dependency" (3e395b5), which is the change that makes the
#     proxy work without a DID/VC wallet at all.
#
# Building authsql-postgres for an on-prem install produces a proxy that cannot complete a single
# challenge, and the failure looks like the backend timing out rather than a wrong branch.
print_status "Checking out on-prem branch..."
git checkout on-prem || print_error "Failed to checkout on-prem branch."
git reset --hard origin/on-prem || print_error "Failed to reset to origin/on-prem."

# Build ProxySQL
print_status "Cleaning previous build..."
make clean || print_error "Failed to clean previous build."

print_status "Building ProxySQL with $(nproc) jobs..."
make -j$(nproc) || print_error "Failed to build ProxySQL."

print_status "Installing ProxySQL..."
make install || print_error "Failed to install ProxySQL."

# Ensure ProxySQL user and group exist
print_status "Creating proxysql user and group if not exists..."
id -u proxysql &>/dev/null || useradd -r -s /bin/false proxysql
getent group proxysql &>/dev/null || groupadd -r proxysql
usermod -a -G proxysql proxysql || print_error "Failed to configure proxysql user/group."

# Remove existing PID file if it exists
if [ -f "/var/lib/proxysql/proxysql.pid" ]; then
    print_status "Removing existing PID file..."
    rm -f /var/lib/proxysql/proxysql.pid || print_error "Failed to remove PID file."
fi

# Create systemd service file
print_status "Setting up systemd service file..."
if [ -w /usr/lib/systemd/system ]; then
print_status "/usr/lib/systemd/system is writable"
cat > /usr/lib/systemd/system/proxysql.service << EOL
[Unit]
Description=High Performance Advanced Proxy for MySQL
After=network.target

[Service]
Type=forking
ExecStart=/usr/bin/proxysql --idle-threads -c /etc/proxysql.cnf
PIDFile=/var/lib/proxysql/proxysql.pid
User=proxysql
Group=proxysql
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOL
[ $? -eq 0 ] || print_error "Failed to create systemd service file."
else
    echo "/usr/lib/systemd/system is NOT writable"
    echo "Cannot create systemd service file."
    print_error "ProxySQL service file creation failed."
fi

# Set up configuration file and permissions
print_status "Configuring /etc/proxysql.cnf..."
if [ ! -f "/etc/proxysql.cnf" ]; then
    touch /etc/proxysql.cnf || print_error "Failed to create /etc/proxysql.cnf."
fi

if [ ! -f "$env_file" ]; then
    print_error "Environment file not found: $env_file"
fi

# Remove Windows-style line endings if present
sed -i 's/\r$//' "$env_file"

# Export variables from env file
set -a
source "$env_file"
set +a

# ORG_ID, TENANT_ID and API are customer-specific — every environment talks to
# its own AuthNull host, so none of these may fall back to a shared default.
# Prompt for whichever is missing and persist it to db.env for future add/update/modify runs.
if [ -z "$ORG_ID" ]; then
    read -rp "Enter ORG_ID for this environment: " ORG_ID
    ORG_ID="$(echo "$ORG_ID" | xargs)"
    [ -n "$ORG_ID" ] || print_error "ORG_ID is required."
    echo "ORG_ID=$ORG_ID" | tee -a "$env_file" >/dev/null
fi

if [ -z "$TENANT_ID" ]; then
    read -rp "Enter TENANT_ID for this environment: " TENANT_ID
    TENANT_ID="$(echo "$TENANT_ID" | xargs)"
    [ -n "$TENANT_ID" ] || print_error "TENANT_ID is required."
    echo "TENANT_ID=$TENANT_ID" | tee -a "$env_file" >/dev/null
fi

if [ -z "$API" ]; then
    read -rp "Enter this environment's AuthNull API host (e.g. https://onprem.dev.authnull.com): " API
    API="$(echo "$API" | xargs)"
    [ -n "$API" ] || print_error "API is required."
    echo "API=$API" | tee -a "$env_file" >/dev/null
fi

# The full auth endpoint is the configured host plus this fixed path -- unless authn-service is
# on this machine. An on-prem monolith publishes it on 127.0.0.1:2882, and calling it there needs
# no hostname or IP, so a change of the VM address never breaks database logins. Anything but a
# 200 means it is not here, and API is used.
API_URL="${API%/}/authnull0/api/v1/authn/v3/do-authenticationV4"
LOCAL_API_URL="http://127.0.0.1:2882/authnull0/api/v1/authn/v3/do-authenticationV4"
# POST, the method the route is registered for: an empty body is answered 200 isValid:false.
local_probe_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -X POST -H 'Content-Type: application/json' -d '{}' "$LOCAL_API_URL" || echo 000)"
if [ "$local_probe_code" = "200" ]; then
    print_status "authn-service is on this machine; using $LOCAL_API_URL"
    API_URL="$LOCAL_API_URL"
fi

# The caller token comes from the same place (see CALLER TOKEN URL): authnull-service's loopback
# port when authn-service is local and that port answers (an empty POST is refused 400 or 401,
# which proves the route; nothing, 404 or 5xx does not), otherwise the API host.
TOKEN_URL="${API%/}/api/v1/database/proxy/token"
if [ "$API_URL" = "$LOCAL_API_URL" ]; then
    token_probe_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -X POST -H 'Content-Type: application/json' -d '{}' "$LOCAL_TOKEN_URL" 2>/dev/null)"
    case "${token_probe_code:-000}" in
        000|404|5*)
            echo -e "${YELLOW}WARNING: authn-service is on this machine but $LOCAL_TOKEN_URL answered ${token_probe_code:-nothing}; ProxySQL will fetch its caller token from $TOKEN_URL.${NC}"
            ;;
        *)
            print_status "ProxySQL will fetch its caller token on this machine: $LOCAL_TOKEN_URL"
            TOKEN_URL="$LOCAL_TOKEN_URL"
            ;;
    esac
fi
if [ -n "${PROXY_CLIENT_ID:-}" ] && [[ "$TOKEN_URL" == http://* ]] && ! url_is_loopback "$TOKEN_URL"; then
    echo -e "${RED}WARNING: ProxySQL will NOT send its caller credential: $TOKEN_URL is plain http:// to another machine, and ProxySQL refuses to send connection tokens unencrypted. Database logins then work only while authn-service has AUTHN_REQUIRE_CALLER_AUTH=false. To fix it, give API an https:// address and run the install again; or, on a network you trust, add  allow_insecure_http = true  to the authnull section of /etc/proxysql.cnf and restart proxysql.${NC}"
fi

print_status "Verifying API host is reachable: $API_URL"
# A REACHABLE HOST IS NOT A WORKING ENDPOINT.
#
# This used to be `curl -s -o /dev/null` and nothing else, which succeeds on ANY HTTP response --
# including the 404 you get from a hostname that has no vhost. onprem.prod.authnull.com is exactly
# that case: it has no server_name in nginx, so requests fall through to the first server block and
# return 404. The installer would report the API verified, and every MFA-gated login would fail
# afterwards with nothing pointing back here.
#
# do-authenticationV4 is a POST endpoint. A GET against it should not 404: a 404 means the path is
# not routed to authn-service at all. 405 (method not allowed) or 400 both prove it IS routed, so
# they are accepted.
#
# Probed with POST, the method the route is registered for. A GET is answered 404 by authn-service
# itself (its router has no method-not-allowed handling), so on 127.0.0.1:2882 -- where nginx is not
# in front -- a GET failed the install here, before the authnull section was written, the config
# permissions fixed or ProxySQL started. An empty JSON body is answered 200 with isValid:false.
api_probe_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST -H 'Content-Type: application/json' -d '{}' "$API_URL" || echo 000)"
case "$api_probe_code" in
    000)
        print_error "Could not reach '$API_URL' at all. Check the API host in $env_file and network connectivity."
        ;;
    404)
        print_error "'$API_URL' returned 404 -- the host is reachable but this path is not routed to authn-service. Check the hostname has an nginx vhost with a /authnull0/api/v1/authn/ location (onprem.prod.authnull.com does NOT)."
        ;;
    5*)
        print_error "'$API_URL' returned $api_probe_code. The endpoint is routed but the service behind it is failing; fix that before installing."
        ;;
    *)
        print_status "API endpoint responded $api_probe_code (routed)."
        ;;
esac

# Write the authnull section to proxysql.cnf
#
# REPLACED, not appended and not skipped. An unconditional append left two sections after a
# re-install, and whichever the parser reached last silently won. But skipping when one exists is
# worse: make install from proxysql-v3-alpha/on-prem ships /etc/proxysql.cnf WITH an authnull
# section (org_id=2, api_url=onprem.dev.authnull.com), so the skip fired on every fresh install
# and the real org and URL were never written. Remove whatever block is there, then write ours.
awk '
    /^[[:space:]]*authnull[[:space:]]*=/ { skip = 1 }
    skip { if ($0 ~ /}/) { skip = 0 }; next }
    { print }
' /etc/proxysql.cnf > /etc/proxysql.cnf.tmp && mv /etc/proxysql.cnf.tmp /etc/proxysql.cnf \
    || print_error "Failed to remove the existing authnull section from /etc/proxysql.cnf."

# ProxySQL's own credential to authn-service, when db.env carries one. The file is root:proxysql
# 0640 (below), so only ProxySQL can read the secret.
CALLER_LINES="$(authnull_caller_lines)"
cat >> /etc/proxysql.cnf << EOL

authnull =
{
    org_id = $ORG_ID
    tenant_id = $TENANT_ID
    api_url = "$API_URL"
${CALLER_LINES}
}
EOL
[ $? -eq 0 ] || print_error "Failed to update /etc/proxysql.cnf."
if [ -n "$CALLER_LINES" ]; then print_status "ProxySQL caller credential $PROXY_CLIENT_ID written to /etc/proxysql.cnf (secret not shown)"; fi

# The AuthNull MFA hook runs only on the clear-text password path. ProxySQL's default for the
# Postgres frontend is SCRAM-SHA-256 (3), which never reaches the hook: every login is refused
# with "Access denied ... (using password: YES)" and authn-service is never called. 1 = clear
# text. The file is read on first start only; it is applied through the admin interface as well
# once ProxySQL is up, below.
if ! grep -qE '^[[:space:]]*pgsql_variables[[:space:]]*=' /etc/proxysql.cnf; then
cat >> /etc/proxysql.cnf << EOL

pgsql_variables =
{
    authentication_method = 1
    monitor_enabled = false
}
EOL
fi

# The admin login (see proxysql_admin_cnf): db.env's, never admin:admin, on this machine only.
if [ -z "${PROXYSQL_ADMIN_USER:-}" ] || [ -z "${PROXYSQL_ADMIN_PASSWORD:-}" ]; then
    echo -e "${RED}WARNING: db.env has no PROXYSQL_ADMIN_USER / PROXYSQL_ADMIN_PASSWORD (a db.env from an older console). ProxySQL keeps its default admin login, which exposes every managed password to anyone who can reach port 6032: download a fresh db.env from the console and run the installer again.${NC}"
elif ! [[ "$PROXYSQL_ADMIN_USER" =~ ^[A-Za-z0-9_-]+$ ]]; then
    print_error "PROXYSQL_ADMIN_USER in db.env must be letters, digits, '_' or '-'."
elif ! proxysql_admin_secret_ok "$PROXYSQL_ADMIN_PASSWORD"; then
    print_error "PROXYSQL_ADMIN_PASSWORD in db.env must be at least 12 letters, digits, '_' or '-', and not 'admin'. Download a fresh db.env from the console."
else
    print_status "Setting ProxySQL's admin login from db.env, on 127.0.0.1 only..."
    proxysql_admin_cnf /etc/proxysql.cnf "$PROXYSQL_ADMIN_USER" "$PROXYSQL_ADMIN_PASSWORD" \
        || print_error "Failed to set the admin login in /etc/proxysql.cnf."
fi

# Set permissions
print_status "Setting permissions for /etc/proxysql.cnf..."
# make install leaves it root-only (0600). systemd runs ProxySQL as proxysql, which then cannot
# read its config and exits at once ("Result: protocol", no log written). root:proxysql 0640 lets
# it read the file while keeping the admin credentials in it from other users.
chown root:proxysql /etc/proxysql.cnf || print_error "Failed to chown /etc/proxysql.cnf."
chmod 640 /etc/proxysql.cnf || print_error "Failed to chmod /etc/proxysql.cnf."

# Create and set permissions for /var/lib/proxysql/
print_status "Setting up /var/lib/proxysql/..."
mkdir -p /var/lib/proxysql/ || print_error "Failed to create /var/lib/proxysql/."
chown proxysql:proxysql /var/lib/proxysql/ || print_error "Failed to chown /var/lib/proxysql/."

# Reload systemd daemon
print_status "Reloading systemd daemon..."
systemctl daemon-reload || print_error "Failed to reload systemd daemon."

# Stop any running ProxySQL instances
print_status "Stopping any running ProxySQL instances..."
killall proxysql 2>/dev/null || true

# Start ProxySQL service
print_status "Starting ProxySQL service..."
proxysql_started_at="$(date '+%Y-%m-%d %H:%M:%S')"
systemctl restart proxysql || print_error "Failed to restart proxysql service."

# Enable ProxySQL to start on boot
print_status "Enabling ProxySQL service on boot..."
systemctl enable proxysql || print_error "Failed to enable proxysql service."

print_status "ProxySQL setup completed successfully!"
echo "You can check the status with: systemctl status proxysql"

if agent_status proxysql; then
    print_status "ProxySQL service is running successfully."
else
    print_error "ERROR: ProxySQL service failed to start."
    exit 1
fi

# The file is ignored when /var/lib/proxysql/proxysql.db already exists (a re-install), so what it
# sets is applied through the admin interface too. That interface is signed in with whichever login
# works now: db.env's (a fresh install, from the file; or an earlier run of this) or the build's
# default. Some builds close a connection whose username has no comma, hence the ",setup" forms.
# The password goes in MYSQL_PWD, not on the command line where `ps` shows it.
sleep 3
admin_user="" admin_pass=""
for cand in "${PROXYSQL_ADMIN_USER:-}:${PROXYSQL_ADMIN_PASSWORD:-}" "${PROXYSQL_ADMIN_USER:-},setup:${PROXYSQL_ADMIN_PASSWORD:-}" \
            "admin,setup:admin" "admin:admin"; do
    u="${cand%%:*}" p="${cand#*:}"
    [ -n "$u" ] && [ -n "$p" ] && [ "$u" != ",setup" ] || continue
    if MYSQL_PWD="$p" mysql -u "$u" -h 127.0.0.1 -P 6032 --ssl-mode=DISABLED -N -e "SELECT 1" >/dev/null 2>&1; then
        admin_user="$u" admin_pass="$p"; break
    fi
done
[ -n "$admin_user" ] || print_error "Could not sign in to ProxySQL's admin interface with db.env's login or the default."
proxysql_admin() { MYSQL_PWD="$admin_pass" mysql -u "$admin_user" -h 127.0.0.1 -P 6032 --ssl-mode=DISABLED -N "$@"; }

print_status "Setting ProxySQL's Postgres authentication to clear text, and its health check off..."
proxysql_pgsql_settings_sql | proxysql_admin \
    || print_error "Failed to apply the Postgres settings to ProxySQL."

# Before the admin login changes below: proxysql_admin signs in with the login found above.
sync_proxysql_mysql_version

# Whether ProxySQL will present its caller credential, as it said on starting (see CALLER TOKEN
# URL). It is logged a few seconds after the start; older builds say nothing, and nothing is shown.
caller_line=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
    caller_line="$(journalctl -u proxysql --since "$proxysql_started_at" --no-pager 2>/dev/null | grep -m 1 -F '[authnull] caller credential')"
    [ -n "$caller_line" ] && break
    sleep 1
done
case "$caller_line" in
    *"not used"*)
        echo -e "${RED}WARNING: ProxySQL will NOT present its caller credential: ${caller_line#*caller credential not used: }${NC}"
        echo -e "${RED}Keep AUTHN_REQUIRE_CALLER_AUTH=false on authn-service until this is fixed, or every database login is refused.${NC}"
        ;;
    *"tokens from"*)
        print_status "ProxySQL presents its caller credential (${caller_line#*caller credential }). authn-service can require it (AUTHN_REQUIRE_CALLER_AUTH=true)."
        ;;
esac

if [ -n "${PROXYSQL_ADMIN_USER:-}" ] && proxysql_admin_secret_ok "${PROXYSQL_ADMIN_PASSWORD:-}"; then
    print_status "Applying ProxySQL's admin login and 127.0.0.1-only admin interfaces..."
    proxysql_admin_sql "$PROXYSQL_ADMIN_USER" "$PROXYSQL_ADMIN_PASSWORD" | proxysql_admin \
        || print_error "Failed to apply the admin login to ProxySQL."
    sleep 2
    MYSQL_PWD="$PROXYSQL_ADMIN_PASSWORD" mysql -u "$PROXYSQL_ADMIN_USER" -h 127.0.0.1 -P 6032 --ssl-mode=DISABLED -N -e "SELECT 1" >/dev/null 2>&1 \
        || print_error "ProxySQL does not accept db.env's admin login after applying it."
    if MYSQL_PWD=admin mysql -u admin -h 127.0.0.1 -P 6032 --ssl-mode=DISABLED -N -e "SELECT 1" >/dev/null 2>&1; then
        print_error "ProxySQL still accepts admin:admin."
    fi
    print_status "ProxySQL admin: db.env's login, on 127.0.0.1 only; admin:admin refused."
fi
unset admin_pass
# # Restart db agent once again to ensure connectivity to proxysql
# print_status "Restarting db-agent service to ensure connectivity to ProxySQL..."
# systemctl restart db-agent || print_error "Failed to restart db-agent service."
# if agent_status "$service_binary"; then
#     print_status "db-agent service is running successfully."
# else
#     print_error "ERROR: db-agent service failed to start after ProxySQL installation."
#     exit 1
# fi
else
    echo -e "${YELLOW}Skipping ProxySQL: answered '$user_input'.${NC}"
    systemctl is-active --quiet proxysql && proxysql_done=yes
fi
# The agent was started before ProxySQL existed and keeps retrying it; restart it now that ProxySQL
# runs, so it registers the databases at once instead of logging connection errors for minutes.
if [ "$have_dbs" = "yes" ]; then
    print_status "Restarting the agent now that ProxySQL is running..."
    systemctl restart db-agent || true
    sleep 3
fi
finish_install "$have_dbs" "$proxysql_done" || exit 1

elif [ "$ACTION" = "add" ]; then
    if [ ! -d "$dir" ]; then
    echo "Directory does not exist. Exiting"
    exit 1
  else
    echo "Directory exists: $dir"
    cd "$dir" 
    fi
    add_database
    sync_proxysql_mysql_version_now
    # Restart agent to apply changes
    echo -e "${GREEN}=> Restarting agent service to apply new configuration...${NC}${NORMAL}"
    restart_agent_checked

elif [ "$ACTION" = "delete" ]; then
    if [ ! -d "$dir" ]; then
    echo "Directory does not exist. Exiting"
    exit 1
  else
    echo "Directory exists: $dir"
    cd "$dir" 
    fi 
    delete_database
    # Restart agent to apply changes
    echo -e "${GREEN}=> Restarting agent service to apply changes...${NC}${NORMAL}"
    restart_agent_checked

elif [ "$ACTION" = "modify" ]; then
    if [ ! -d "$dir" ]; then
    echo "Directory does not exist. Exiting"
    exit 1
  else
    echo "Directory exists: $dir"
    cd "$dir"  
    fi
    modify_database
    sync_proxysql_mysql_version_now
    # Restart agent to apply changes
    echo -e "${GREEN}=> Restarting agent service to apply changes...${NC}${NORMAL}"
    restart_agent_checked

elif [ "$ACTION" = "update" ]; then
    echo -e "${GREEN}=> Starting Database Agent Update...${NC}${NORMAL}"
    
    # Check if running as root or with sudo
    if [ "$EUID" -ne 0 ]; then
        echo "This script must be run as root or with sudo."
        exit 1
    fi
    
    if [ ! -d "$dir" ]; then
        echo "Directory does not exist: $dir"
        exit 1
    fi
    
    echo -e "${YELLOW}=> Stopping existing agent service...${NC}${NORMAL}"
    if agent_status "$service_binary"; then
        sudo systemctl stop db-agent.service || print_error "Failed to stop db-agent service."
        sleep 2
        echo -e "${GREEN}=> Agent service stopped successfully.${NC}${NORMAL}"
    else
        echo -e "${YELLOW}=> Agent service is not running.${NC}${NORMAL}"
    fi
    
    cd "$dir" || exit 1
    
    echo -e "${GREEN}=> Downloading the latest agent binary from git...${NC}${NORMAL}"
    # Backup existing agent
    if [ -f "db-agent" ]; then
        cp db-agent db-agent.backup
        echo -e "${YELLOW}=> Backed up existing agent to db-agent.backup${NC}${NORMAL}"
    fi
    
    # Download latest agent
    wget -O db-agent https://raw.githubusercontent.com/authnull0/database-agent/on-prem/authnull-db-agent || print_error "Failed to download agent binary."
    
    # Make the agent file executable
    chmod +x db-agent
    echo -e "${GREEN}=> Agent binary downloaded and made executable.${NC}${NORMAL}"
    

    echo -e "${GREEN}=> Starting agent service...${NC}${NORMAL}"
    sudo systemctl start db-agent.service || print_error "Failed to start db-agent service."
    sleep 3
    
    echo -e "${GREEN}=> Checking agent service status...${NC}${NORMAL}"
    if agent_status "$service_binary"; then
        echo -e "${GREEN}=> Agent service is running successfully.${NC}${NORMAL}"
        systemctl status db-agent
    else
        echo -e "${RED}=> ERROR: Agent service failed to start after update.${NC}${NORMAL}"
        exit 1
    fi
    
    echo -e "${GREEN}=> Database Agent Update completed successfully!${NC}${NORMAL}"

elif [ "$ACTION" = "uninstall" ]; then
    echo -e "${GREEN}=> Starting Database Agent Uninstall...${NC}${NORMAL}"
    
    # Check if running as root or with sudo
    if [ "$EUID" -ne 0 ]; then
        echo "This script must be run as root or with sudo."
        exit 1
    fi
    
    # Confirmation prompt
    echo -e "${RED}WARNING: This will remove the database agent service and all associated files.${NC}${NORMAL}"
    read -rp "Are you sure you want to uninstall? (yes/no): " confirm
    if [[ "$confirm" != "yes" ]]; then
        echo "Uninstall cancelled."
        exit 0
    fi
    
    echo -e "${YELLOW}=> Checking if agent service is running...${NC}${NORMAL}"
    if agent_status "$service_binary"; then
        echo -e "${YELLOW}=> Stopping agent service...${NC}${NORMAL}"
        sudo systemctl stop db-agent.service || print_error "Failed to stop db-agent service."
        sleep 2
        echo -e "${GREEN}=> Agent service stopped successfully.${NC}${NORMAL}"
    else
        echo -e "${YELLOW}=> Agent service is not running.${NC}${NORMAL}"
    fi
    
    echo -e "${YELLOW}=> Disabling agent service from boot...${NC}${NORMAL}"
    sudo systemctl disable db-agent.service 2>/dev/null || echo "Service was not enabled."
    
    echo -e "${YELLOW}=> Removing service file...${NC}${NORMAL}"
    if [ -f "$service_dst" ]; then
        sudo rm -f "$service_dst"
        echo -e "${GREEN}=> Service file removed: $service_dst${NC}${NORMAL}"
    fi
    
    if [ -f "$service_src" ]; then
        rm -f "$service_src"
        echo -e "${GREEN}=> Service file removed: $service_src${NC}${NORMAL}"
    fi
    
    echo -e "${YELLOW}=> Reloading systemd daemon...${NC}${NORMAL}"
    sudo systemctl daemon-reload || echo "Failed to reload systemd daemon."
    
    
    echo -e "${YELLOW}=> Removing agent directory: $dir${NC}${NORMAL}"
    if [ -d "$dir" ]; then
        rm -rf "$dir"
        echo -e "${GREEN}=> Agent directory removed: $dir${NC}${NORMAL}"
    fi
    
    echo -e "${YELLOW}=> Verifying service removal...${NC}${NORMAL}"
    if ! agent_status "$service_binary"; then
        echo -e "${GREEN}=> Confirmed: Agent service is not running.${NC}${NORMAL}"
    else
        echo -e "${RED}=> WARNING: Agent process still detected.${NC}${NORMAL}"
    fi
    
    echo -e "${GREEN}=> Database Agent Uninstall completed successfully!${NC}${NORMAL}"
    
fi

