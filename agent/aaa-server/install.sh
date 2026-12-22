#!/usr/bin/env bash
#
# SOURCE OF TRUTH: authnull-service/onprem/aaa-server. The copy in windows-endpoint branch radius
# is published from there by publish.sh -- edit it there.
#
# Installer for authnull-aaa, AuthNull's RADIUS + TACACS+ server. Runs on the host that will
# take your network devices' logins.
#
#   curl -fsSL https://github.com/authnull0/windows-endpoint/raw/radius/agent/aaa-server/install.sh -o install.sh
#   sudo bash install.sh                  asks you to paste the console's app.env (no file to copy)
#   sudo bash install.sh ./app.env        or install from a file
#   sudo bash install.sh --check          preflight only, changes nothing
#
# Read it before running it -- it runs as root.
#
# Downloads the binary, config template and systemd unit into a temporary directory, checks them
# against SHA256SUMS, then installs. app.env: write it from app.env.example after registering the server.
# Mirrors: AAA_BASE_URL=https://mirror.example/aaa-server
#
# Safe to run again: the binary and unit are replaced, /etc/authnull/aaa.yml is never overwritten, and a
# different app.env passed in replaces the current one, which is kept as app.env.bak-<time>.
#
# Console-managed servers (app.env has a SERVER_TOKEN, as the console's app.env download does): the
# devices come from the AuthNull console, so aaa.yml is written ready to use (no example devices, no
# upstream) and the service starts. Only an untouched template from an earlier run is replaced.

set -euo pipefail

readonly BASE="${AAA_BASE_URL:-https://github.com/authnull0/windows-endpoint/raw/radius/agent/aaa-server}"
readonly SVC_USER="authnull-aaa"
readonly BIN_DEST="/usr/local/bin/authnull-aaa"
readonly CONF_DIR="/etc/authnull"
readonly ENV_FILE="${CONF_DIR}/app.env"
readonly CFG_FILE="${CONF_DIR}/aaa.yml"
readonly STATE_DIR="/var/lib/authnull-aaa"
readonly LOG_DIR="/var/log/authnull-aaa"
readonly UNIT_FILE="/etc/systemd/system/authnull-aaa.service"
readonly LOGROTATE_FILE="/etc/logrotate.d/authnull-aaa"

die()  { printf '  \033[31mfail\033[0m  %s\n' "$*" >&2; exit 1; }
warn() { printf '  \033[33mwarn\033[0m  %s\n' "$*" >&2; }
ok()   { printf '  \033[32mok\033[0m    %s\n' "$*"; }
say()  { printf '  %s\n' "$*"; }

have_systemd() { [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; }

# Makes a directory (traverse) or file (read) usable by the service account, without loosening it for
# anyone else: a root-group one gets group ${SVC_USER}; one shared with another group (the RADIUS
# bridge's freerad) keeps it and gains an ACL entry for ${SVC_USER}. A config written by hand as root
# before installing (root:root 0600 under a root-only directory) used to be kept as it was, and the
# service crash-looped on "permission denied".
grant_service_access() {
	local path="$1" test_op mode
	if [ -d "$path" ]; then test_op=-x; mode=0750; else test_op=-r; mode=0640; fi
	command -v runuser >/dev/null 2>&1 || return 0
	runuser -u "$SVC_USER" -- test "$test_op" "$path" && return 0
	if [ "$(stat -c %G "$path")" = root ]; then
		chgrp "$SVC_USER" "$path" && chmod "$mode" "$path"
	elif command -v setfacl >/dev/null 2>&1; then
		if [ -d "$path" ]; then setfacl -m "u:${SVC_USER}:rx" "$path"; else setfacl -m "u:${SVC_USER}:r" "$path"; fi
	fi
	runuser -u "$SVC_USER" -- test "$test_op" "$path" ||
		die "${SVC_USER} cannot $([ -d "$path" ] && echo open || echo read) ${path} (group $(stat -c %G "$path")): give it access (setfacl -m u:${SVC_USER}:r... from the acl package) and run this again"
	ok "access            ${path} for ${SVC_USER}"
}

# The keys an app.env from the console must have a value for.
readonly REQUIRED_KEYS="API_BASE_URL ORG_ID TENANT_ID SERVER_TOKEN"

# Prints the first required key file $1 has no value for; nothing when all are there.
missing_key() {
	local k
	for k in $REQUIRED_KEYS; do
		tr -d '\r' < "$1" | grep -Eq "^${k}=[^[:space:]]+" || { echo "$k"; return; }
	done
}

# Reads an app.env pasted into the terminal (stdin) into file $1. A paste arrives all at once, so
# the input ends once nothing more has come for PASTE_IDLE_SEC and every required key is in; a
# pause before that keeps waiting. Ctrl+D ends it too. With $2=1, an empty first line means
# "keep the installed app.env": returns 1 with nothing read.
read_pasted_env() {
	local out="$1" keep_ok="${2:-0}" line rc first=1
	: > "$out"
	while :; do
		line=""
		# "&& rc=0 || rc=$?": a failed read must not end the script under set -e.
		if [ "$first" -eq 1 ]; then
			IFS= read -r line && rc=0 || rc=$?
		else
			IFS= read -r -t "${PASTE_IDLE_SEC:-2}" line && rc=0 || rc=$?
		fi
		if [ "$first" -eq 1 ] && [ "$rc" -eq 0 ] && [ -z "${line//[[:space:]]/}" ] && [ "$keep_ok" -eq 1 ]; then
			return 1
		fi
		first=0
		if [ -n "$line" ] || [ "$rc" -eq 0 ]; then printf '%s\n' "$line" >> "$out"; fi
		if [ "$rc" -eq 0 ]; then continue; fi
		# Timed out (status > 128) part-way through: the paste is not complete yet.
		if [ "$rc" -gt 128 ] && [ -n "$(missing_key "$out")" ]; then continue; fi
		return 0
	done
}

# Ports 1812/1813 UDP and 49 TCP free, systemd present. Changes nothing.
preflight() {
	local bad=0 out p proto port
	if command -v ss >/dev/null 2>&1; then
		for p in udp:1812 udp:1813 tcp:49; do
			proto="${p%%:*}"; port="${p##*:}"
			if [ "$proto" = udp ]; then out="$(ss -H -lun "sport = :${port}" 2>/dev/null)"; else out="$(ss -H -ltn "sport = :${port}" 2>/dev/null)"; fi
			if [ -n "$out" ]; then
				warn "${port}/${proto} is already in use (another RADIUS or TACACS+ server on this host?)"; bad=1
			else
				ok "${port}/${proto} is free"
			fi
		done
	else
		warn "ss not found; cannot check the ports"
	fi
	if have_systemd; then ok "systemd present"; else warn "no systemd here: the service cannot be installed; run authnull-aaa by hand"; bad=1; fi
	return "$bad"
}

# aaa.yml for a console-managed server: the console's devices are pulled with the SERVER_TOKEN, so no
# clients or upstreams here (without an upstream, AuthNull checks the passwords). Ready to start.
write_managed_config() {
	cat > "${TMP}/aaa.yml.managed" <<EOF
# authnull-aaa. Devices come from the AuthNull console (SERVER_TOKEN in app.env): add them under
# Network Devices; this server picks them up within a minute. Devices listed under clients: here are
# used too. No upstreams: AuthNull checks the passwords (add an NPS / ISE / ClearPass upstream to use AD).
listen:
  radius_auth: ":1812"   # UDP
  radius_acct: ":1813"   # UDP
  tacacs: ":49"          # TCP
clients: []
spool:
  dir: ${STATE_DIR}/spool
  max_mb: 256
log_path: ${LOG_DIR}/aaa.log
EOF
	install -m 0640 -o root -g "$SVC_USER" "${TMP}/aaa.yml.managed" "$CFG_FILE"
}

# The daemon appends to its log forever and keeps it open: logrotate trims it with copytruncate.
# Rewritten on every run (same content); skipped where logrotate is not installed.
install_logrotate() {
	if ! command -v logrotate >/dev/null 2>&1; then
		warn "logrotate not found: ${LOG_DIR}/aaa.log is never rotated; install logrotate and run this again"
		return 0
	fi
	cat > "$LOGROTATE_FILE" <<EOF
${LOG_DIR}/*.log {
	daily
	rotate 14
	compress
	missingok
	notifempty
	copytruncate
}
EOF
	chmod 0644 "$LOGROTATE_FILE"
	ok "installed         ${LOGROTATE_FILE} (daily, 14 kept)"
}

readonly FW_SCRIPT="/usr/local/sbin/authnull-aaa-firewall"
readonly FW_UNIT="/etc/systemd/system/authnull-aaa-firewall"

# The firewall sync (FW_SCRIPT): lets each device through ufw, so nothing has to be opened by hand
# when a device is added in the console. Written here, not downloaded: no new file to publish.
write_firewall_script() {
	cat > "$1" <<'SCRIPT'
#!/usr/bin/env bash
# Installed by the authnull-aaa installer. Keeps ufw in step with this AAA server's devices: a device
# with a RADIUS secret may reach RADIUS (1812-1813/udp), one with a TACACS+ key TACACS+ (49/tcp); a
# device that is gone, or no longer has that secret, loses it. Only rules this script added (listed
# in STATE as "ADDRESS radius|tacacs") are touched. Nothing happens while ufw is off.
set -euo pipefail
readonly CONSOLE=/var/lib/authnull-aaa/console-devices.json
readonly CFG=/etc/authnull/aaa.yml
readonly STATE=/var/lib/authnull-aaa-firewall/allowed

command -v ufw >/dev/null 2>&1 || exit 0
ufw status 2>/dev/null | grep -q '^Status: active' || exit 0

# "ADDRESS radius" / "ADDRESS tacacs" for each device: from the console (console-devices.json, whose
# clients list address before their secrets) and aaa.yml's clients.
services() {
	if [ -r "$CONSOLE" ]; then
		{ grep -oE '"(address|radius_secret|tacacs_key)"[[:space:]]*:[[:space:]]*"([^"\\]|\\.)*"' "$CONSOLE" || true; } |
			awk '{ k = substr($0, 2); sub(/".*/, "", k); v = $0; sub(/^[^:]*:[[:space:]]*"/, "", v); sub(/"$/, "", v) }
				k == "address" { a = v } k == "radius_secret" && v != "" { print a " radius" } k == "tacacs_key" && v != "" { print a " tacacs" }'
	fi
	if [ -r "$CFG" ]; then
		awk 'function flush() { if (a != "") { if (r) print a " radius"; if (t) print a " tacacs" } a = ""; r = t = 0 }
			function set(v) { sub(/^[^:]*:[[:space:]]*/, "", v); return v !~ /^((""|\047\047)[[:space:]]*)?(#.*)?$/ }
			/^clients:/ { c = 1; next } /^[^[:space:]#]/ { if (c) flush(); c = 0 }
			!c { next }
			/^[[:space:]]*-([[:space:]]|$)/ { flush(); sub(/-/, " ") }
			/^[[:space:]]*address:/ { v = $0; sub(/^[^:]*:[[:space:]]*/, "", v); sub(/[[:space:]]*#.*/, "", v); gsub(/["\047]/, "", v); a = v }
			/^[[:space:]]*radius_secret:/ { r = set($0) } /^[[:space:]]*tacacs_key:/ { t = set($0) }
			END { flush() }' "$CFG"
	fi
}
# Only an IPv4 or IPv6 address or CIDR and a known service, so nothing else ever reaches ufw. A bare
# address (STATE from an older installer) had both rules.
valid() {
	awk 'NF == 1 { print $1 " radius"; print $1 " tacacs"; next } { print }' |
		grep -E '^(([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?|[0-9a-fA-F]*:[0-9a-fA-F:]*(/[0-9]{1,3})?) (radius|tacacs)$' || true
}

# rule allow|delete "ADDRESS SERVICE"
rule() {
	local verb=(allow) addr="${2% *}"
	[ "$1" = delete ] && verb=(delete allow)
	case "${2#* }" in
	radius) ufw "${verb[@]}" from "$addr" to any port 1812:1813 proto udp >/dev/null ;;
	tacacs) ufw "${verb[@]}" from "$addr" to any port 49 proto tcp >/dev/null ;;
	esac
}
port() { [ "${1#* }" = radius ] && echo "${1% *} on 1812-1813/udp (RADIUS)" || echo "${1% *} on 49/tcp (TACACS+)"; }
has() { local x="$1" y; shift; for y in "$@"; do [ "$x" = "$y" ] && return 0; done; return 1; }

mkdir -p -m 0700 "${STATE%/*}"
mapfile -t want < <(services | valid | sort -u)
mapfile -t had < <([ -r "$STATE" ] && valid < "$STATE" | sort -u)
keep=()
for a in "${had[@]}"; do
	if has "$a" "${want[@]}"; then keep+=("$a")
	elif rule delete "$a"; then echo "removed $(port "$a") (no longer needed)"
	else keep+=("$a"); echo "could not remove $(port "$a"); trying again next time" >&2
	fi
done
for a in "${want[@]}"; do
	has "$a" "${had[@]}" && continue
	if rule allow "$a"; then keep+=("$a"); echo "allowed $(port "$a")"
	else echo "could not allow $(port "$a"); trying again next time" >&2
	fi
done
printf '%s\n' "${keep[@]}" > "${STATE}.tmp"
mv "${STATE}.tmp" "$STATE"
SCRIPT
}

# Runs the firewall sync whenever the devices change (path unit), hourly (a ufw switched on later),
# and now.
install_firewall_sync() {
	write_firewall_script "${TMP}/firewall"
	install -m 0755 -o root -g root "${TMP}/firewall" "$FW_SCRIPT"
	cat > "${FW_UNIT}.service" <<EOF
[Unit]
Description=Let the AuthNull AAA server's devices through ufw

[Service]
Type=oneshot
ExecStart=${FW_SCRIPT}
EOF
	cat > "${FW_UNIT}.path" <<EOF
[Unit]
Description=Let a device added in AuthNull through ufw as soon as it arrives

[Path]
PathChanged=${STATE_DIR}/console-devices.json
PathChanged=${CFG_FILE}

[Install]
WantedBy=multi-user.target
EOF
	cat > "${FW_UNIT}.timer" <<EOF
[Unit]
Description=Check ufw against the AuthNull AAA server's devices every hour

[Timer]
OnBootSec=2min
OnUnitActiveSec=1h

[Install]
WantedBy=timers.target
EOF
	chmod 0644 "${FW_UNIT}.service" "${FW_UNIT}.path" "${FW_UNIT}.timer"
	systemctl daemon-reload
	if systemctl enable --now authnull-aaa-firewall.path authnull-aaa-firewall.timer >/dev/null 2>&1; then
		ok "enabled           firewall sync (ufw follows your devices)"
	else
		warn "could not enable the firewall sync: open 1812-1813/udp and 49/tcp to each device by hand"
	fi
	if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
		systemctl start authnull-aaa-firewall.service || warn "firewall sync failed: journalctl -u authnull-aaa-firewall"
	fi
}

main() {
	if [ "${1:-}" = "--check" ]; then
		if preflight; then ok "preflight passed"; exit 0; fi
		warn "preflight found problems"; exit 1
	fi
	[ "$(id -u)" -eq 0 ] || die "must run as root: sudo bash install.sh"

	# Checked before anything is downloaded, so a wrong path fails with nothing changed.
	local env_src="${1:-}"
	# No file given, and someone at the terminal: they paste the console's app.env instead of
	# copying the file to this machine. Read from /dev/tty, as stdin may be this script (curl | bash).
	if [ -z "$env_src" ] && { : < /dev/tty; } 2>/dev/null; then
		PASTED_ENV="$(mktemp)"
		chmod 0600 "$PASTED_ENV"
		trap 'rm -f "$PASTED_ENV"' EXIT
		local keep=0
		[ -f "$ENV_FILE" ] && keep=1
		echo
		say "Paste the app.env from the AuthNull console (RADIUS Servers > your server > Copy app.env),"
		if [ "$keep" -eq 1 ]; then
			say "then press Enter. Or press Enter now to keep the installed ${ENV_FILE}."
		else
			say "then press Enter."
		fi
		if read_pasted_env "$PASTED_ENV" "$keep" < /dev/tty; then
			local missing
			missing="$(missing_key "$PASTED_ENV")"
			[ -z "$missing" ] || die "the pasted text has no value for ${missing}: copy the whole app.env from the console and run this again"
			env_src="$PASTED_ENV"
			ok "app.env pasted    ($(grep -c '=' "$PASTED_ENV") settings)"
		else
			say "keeping ${ENV_FILE}"
		fi
	fi
	if [ -n "$env_src" ]; then
		[ -f "$env_src" ] || die "app.env not found: ${env_src} -- write it from app.env.example"
		local k
		for k in API_BASE_URL ORG_ID TENANT_ID; do
			grep -Eq "^${k}=[^[:space:]]+" "$env_src" || die "${env_src} has no value for ${k} -- fix it (see app.env.example)"
		done
		grep -Eq "^RADIUS_SERVER_ID=[^[:space:]]+" "$env_src" ||
			say "note: ${env_src} has no RADIUS_SERVER_ID: login events and accounting wait on disk (spool) until it is set and the service restarted, and the console cannot show this server's health."
	fi

	if command -v curl >/dev/null 2>&1; then
		fetch() { curl -fsSL "$1" -o "$2"; }
	elif command -v wget >/dev/null 2>&1; then
		fetch() { wget -q "$1" -O "$2"; }
	else
		die "neither curl nor wget is available"
	fi
	command -v sha256sum >/dev/null 2>&1 || die "sha256sum not found; it is needed to verify the download"

	local arch
	case "$(uname -m)" in
		x86_64|amd64)  arch="amd64" ;;
		aarch64|arm64) arch="arm64" ;;
		*) die "unsupported architecture: $(uname -m)" ;;
	esac
	local binary="authnull-aaa-linux-${arch}"

	TMP="$(mktemp -d)"
	trap 'rm -rf "$TMP" ${PASTED_ENV:+"$PASTED_ENV"}' EXIT

	echo
	say "AuthNull AAA server"
	say "downloading from ${BASE}"
	echo
	local f
	for f in "$binary" aaa.yml.example authnull-aaa.service SHA256SUMS; do
		fetch "${BASE}/${f}" "${TMP}/${f}" || die "could not download ${f} from ${BASE}"
		say "got ${f}"
	done

	# Verified before anything runs as root. All three files must be listed -- a file missing from
	# SHA256SUMS is a failure, not a pass. SHA256SUMS comes from the same place as the files, so this
	# catches a broken or partial download, not a tampered one; that rests on HTTPS to GitHub.
	( cd "$TMP" &&
		grep -E "[ *](${binary}|aaa\.yml\.example|authnull-aaa\.service)\$" SHA256SUMS > want.sums &&
		[ "$(wc -l < want.sums)" -eq 3 ] &&
		sha256sum --quiet --check want.sums ) \
		|| die "checksum mismatch -- the download is incomplete or corrupt; nothing was installed"
	ok "checksums verified"

	# The service account: no login, no home.
	if ! id "$SVC_USER" >/dev/null 2>&1; then
		useradd --system --user-group --no-create-home --home-dir "$STATE_DIR" --shell /usr/sbin/nologin "$SVC_USER" \
			|| die "could not create user ${SVC_USER}"
		ok "created user      ${SVC_USER}"
	fi

	install -m 0755 -o root -g root "${TMP}/${binary}" "$BIN_DEST"
	ok "installed         ${BIN_DEST} ($("$BIN_DEST" --version 2>/dev/null || echo unknown))"

	# Holds secrets, so root:authnull-aaa 0750. An existing directory (the RADIUS bridge's, on a
	# host that has both) is left as it is.
	[ -d "$CONF_DIR" ] || install -d -m 0750 -o root -g "$SVC_USER" "$CONF_DIR"
	install -d -m 0750 -o "$SVC_USER" -g "$SVC_USER" "$STATE_DIR"
	# An existing log directory keeps its owner; the daemon falls back to stderr (journald) if it cannot write.
	if [ -d "$LOG_DIR" ]; then
		if command -v runuser >/dev/null 2>&1 && ! runuser -u "$SVC_USER" -- test -w "$LOG_DIR"; then
			warn "${SVC_USER} cannot write ${LOG_DIR} (kept as is): the log goes to journald only"
		fi
	else
		install -d -m 0750 -o "$SVC_USER" -g "$SVC_USER" "$LOG_DIR"
	fi
	install_logrotate

	# Console-managed when the app.env being installed (or, without one, the installed one) has a token.
	local managed=0 env_for_mode="${env_src:-$ENV_FILE}"
	if [ -f "$env_for_mode" ] && tr -d '\r' < "$env_for_mode" | grep -Eq '^SERVER_TOKEN=[^[:space:]]+'; then
		managed=1
	fi

	# was: kept if present, else always the template (add your devices and upstream).
	if [ -f "$CFG_FILE" ] && [ "$managed" -eq 1 ] && cmp -s "$CFG_FILE" "${TMP}/aaa.yml.example"; then
		# The untouched template from an earlier run: nothing of the operator's is in it.
		cp -p "$CFG_FILE" "${CFG_FILE}.template-$(date +%Y%m%d%H%M%S)"
		write_managed_config
		ok "installed         ${CFG_FILE} (devices from the AuthNull console; replaced the unedited template)"
	elif [ -f "$CFG_FILE" ]; then
		ok "kept              ${CFG_FILE} (never overwritten)"
	elif [ "$managed" -eq 1 ]; then
		write_managed_config
		ok "installed         ${CFG_FILE} (devices from the AuthNull console)"
	else
		install -m 0640 -o root -g "$SVC_USER" "${TMP}/aaa.yml.example" "$CFG_FILE"
		ok "installed         ${CFG_FILE} (template: add your devices and upstream)"
	fi

	if [ -n "$env_src" ]; then
		# A file edited on Windows has CRLF endings, and "ORG_ID=2\r" is not a number.
		tr -d '\r' < "$env_src" > "${TMP}/app.env"
		if [ ! -f "$ENV_FILE" ]; then
			install -m 0640 -o root -g "$SVC_USER" "${TMP}/app.env" "$ENV_FILE"
			ok "installed         ${ENV_FILE}"
		elif cmp -s "${TMP}/app.env" "$ENV_FILE"; then
			ok "kept              ${ENV_FILE} (same as ${env_src})"
		else
			# The operator passed this file on purpose, so it replaces the current one, which is kept aside.
			local backup
			backup="${ENV_FILE}.bak-$(date +%Y%m%d%H%M%S)"
			cp -p "$ENV_FILE" "$backup"
			install -m 0640 -o root -g "$SVC_USER" "${TMP}/app.env" "$ENV_FILE"
			ok "installed         ${ENV_FILE} (previous saved as ${backup})"
		fi
	elif [ ! -f "$ENV_FILE" ]; then
		warn "no app.env given and none installed: write ${ENV_FILE} from app.env.example"
	fi

	# The service account must be able to read what it was given -- also a directory and files that
	# were there before this ran (kept as they are otherwise).
	grant_service_access "$CONF_DIR"
	[ -f "$ENV_FILE" ] && grant_service_access "$ENV_FILE"
	[ -f "$CFG_FILE" ] && grant_service_access "$CFG_FILE"

	# A console-managed server reaches authnull-service at HEARTBEAT_URL minus its path; with an https
	# API_BASE_URL there is no default, so without it the server never turns Active nor gets its devices.
	if [ "$managed" -eq 1 ] && [ -f "$ENV_FILE" ] && ! grep -Eq '^HEARTBEAT_URL=[^[:space:]]+' "$ENV_FILE" &&
		grep -Eq '^API_BASE_URL=https://' "$ENV_FILE"; then
		warn "${ENV_FILE} has no HEARTBEAT_URL: set HEARTBEAT_URL=<AuthNull address>/api/v1/radius/heartbeat, then  systemctl restart authnull-aaa"
	fi

	local ready=1
	[ -f "$ENV_FILE" ] || ready=0
	# Only uncommented lines count: the template's comments mention CHANGE-ME too.
	if grep -Eq '^[[:space:]]*[^#[:space:]].*CHANGE-ME' "$CFG_FILE"; then
		warn "${CFG_FILE} still has CHANGE-ME placeholders: replace them with your devices' and upstream's real secrets"
		ready=0
	fi
	if [ "$ready" -eq 1 ] && ! "$BIN_DEST" --check --env "$ENV_FILE" --config "$CFG_FILE"; then
		warn "authnull-aaa --check failed (above): fix it, then start the service"
		ready=0
	fi

	if have_systemd; then
		install -m 0644 -o root -g root "${TMP}/authnull-aaa.service" "$UNIT_FILE"
		systemctl daemon-reload
		if systemctl enable authnull-aaa >/dev/null 2>&1; then ok "enabled           authnull-aaa"; else warn "could not enable authnull-aaa"; fi
		install_firewall_sync
		if [ "$ready" -eq 1 ]; then
			systemctl restart authnull-aaa || die "authnull-aaa did not start: journalctl -u authnull-aaa"
			sleep 2
			systemctl is-active --quiet authnull-aaa || die "authnull-aaa is not running: journalctl -u authnull-aaa -n 50"
			ok "started           authnull-aaa"
		else
			say "not started yet. When the config is done: systemctl start authnull-aaa"
		fi
	else
		warn "no systemd here: the unit was not installed. Run it as the service account, e.g."
		say "  runuser -u ${SVC_USER} -- ${BIN_DEST} --env ${ENV_FILE} --config ${CFG_FILE}"
		say "(binding ports below 1024 needs CAP_NET_BIND_SERVICE or root)"
	fi

	echo
	if [ "$managed" -eq 1 ]; then
		say "Next: add your devices in the AuthNull console (Network Devices); this server picks them up within a minute."
	elif have_systemd && systemctl is-active --quiet authnull-aaa; then
		say "Next: add your devices and upstream in ${CFG_FILE}, then  systemctl reload authnull-aaa"
	else
		say "Next: add your devices and upstream in ${CFG_FILE}, then  systemctl start authnull-aaa"
	fi
	say "Check a file:  ${BIN_DEST} --check --env ${ENV_FILE} --config ${CFG_FILE}"
	say "Log: ${LOG_DIR}/aaa.log, and journalctl -u authnull-aaa"
}

# AAA_INSTALL_SOURCE_ONLY=1: load the functions without running (test/paste_env_test.sh).
[ "${AAA_INSTALL_SOURCE_ONLY:-}" = 1 ] || main "$@"
