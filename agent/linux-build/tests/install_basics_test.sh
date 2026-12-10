#!/usr/bin/env bash
# Test for two things in run_agent.sh that stopped a real install (the .252 lab, 5 Dec):
#  1. With no terminal (TERM unset: a pipe, cloud-init, automation), `tput` failed and `set -e`
#     ended the script on its first lines.
#  2. A database password of 30-odd characters or more was encrypted to base64 wrapped at 64
#     columns, so its ENC(...) value went over two lines and broke data-source.yaml: the agent
#     could not start ("yaml: could not find expected ':'").
#
#   bash agent/linux-build/tests/install_basics_test.sh
set -u
here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../run_agent.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }

# 1. The script's preamble (up to the first function) runs under set -e without a terminal.
pre="$(awk '/^[a-z_]+\(\) \{/ {exit} {print}' "$script")"
out="$(env -u TERM bash -c "$pre
echo reached-the-end" _ install 2>&1)"
case "$out" in *reached-the-end*) ;; *) fail "the preamble stops without a terminal: $out" ;; esac

# 2. encrypt_password gives one line for a long password, and it decrypts back.
fn="$(sed -n '/^encrypt_password() {/,/^}/p' "$script")"
[ -n "$fn" ] || { echo "FAIL: encrypt_password() not found"; exit 1; }
printf 'KEY=%s\n' "$(openssl rand -hex 16)" > "$work/db.env"
long="$(openssl rand -hex 32)" # 64 characters
enc="$(cd "$work" && bash -c "env_file=$work/db.env; $fn
encrypt_password '$long'")"
[ "$(printf '%s\n' "$enc" | wc -l)" = 1 ] || fail "encrypted value is $(printf '%s\n' "$enc" | wc -l) lines: $enc"
key="$(sed -n 's/^KEY=//p' "$work/db.env")"
back="$(printf '%s\n' "$enc" | openssl enc -d -aes-256-cbc -a -A -pbkdf2 -iter 100000 -pass pass:"$key" 2>/dev/null)"
[ "$back" = "$long" ] || fail "does not decrypt back to the password"

# 3. The agent is started before ProxySQL exists (it then retries ProxySQL for minutes): the install
#    restarts it once ProxySQL is running, before reporting success.
inst="$(awk '/^if \[ "\$ACTION" = "install" \]; then/,/^elif \[ "\$ACTION" = "add" \]/' "$script" | sed 's/^[[:space:]]*#.*$//')"
pstart="$(grep -n 'systemctl restart proxysql' <<<"$inst" | tail -1 | cut -d: -f1)"
restart="$(grep -n 'systemctl restart db-agent' <<<"$inst" | tail -1 | cut -d: -f1)"
# The end of the install is finish_install, which reports success only when both services run
# (install_honesty_test.sh).
done_line="$(grep -n 'finish_install ' <<<"$inst" | tail -1 | cut -d: -f1)"
[ -n "$pstart" ] && [ -n "$restart" ] && [ -n "$done_line" ] && [ "$restart" -gt "$pstart" ] && [ "$restart" -lt "$done_line" ] \
  || fail "no agent restart after ProxySQL starts (proxysql start: ${pstart:-none}, restart: ${restart:-none}, done: ${done_line:-none})"

[ "$fails" -eq 0 ] && echo "install_basics_test: all passed" || { echo "$fails failure(s)"; exit 1; }
