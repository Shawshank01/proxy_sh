#!/usr/bin/env bash
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
source "$repo/proxy.sh"
fixture=$(mktemp -d)
fixture=$(cd -- "$fixture" && pwd -P)
trap 'cleanup_script_tmp_dir; rm -rf -- "$fixture"' EXIT
SUDO=""
unset SUDO_USER
export QUOTA_TEST_SPOOL="$fixture/spool"
mkdir -p "$fixture/bin" "$fixture/etc/cron.d" "$fixture/etc/systemd" "$fixture/etc/proxy-sh" \
	"$fixture/lib" "$fixture/run" "$fixture/services" "$QUOTA_TEST_SPOOL"

XRAY_QUOTA_RUNNER="$fixture/lib/quota-check.sh"
XRAY_QUOTA_CRON_STATE="$fixture/etc/proxy-sh/quota-cron.conf"
XRAY_QUOTA_CRON_FILE="$fixture/etc/cron.d/xray-quota-check"
PROXY_QUOTA_SERVICE_FILE="$fixture/etc/systemd/proxy-quota-check.service"
XRAY_QUOTA_SCHEDULER_LOCK="$fixture/run/scheduler.lock"
deployment="$fixture/deploy with spaces 15% complete"
mkdir -p "$deployment/xray"
cd "$deployment"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

# The real checks reject a user-controlled ancestor and symlink.
if trusted_root_quota_directory "$fixture"; then fail 'Trusted a temporary directory'; fi
ln -s "$repo/proxy.sh" "$fixture/symlink"
if root_owned_quota_path "$fixture/symlink"; then fail 'Trusted a symlink'; fi

(
	mkdir -p "$fixture/both/xray" "$fixture/both/hysteria/config"
	cd "$fixture/both"
	touch xray/{server.jsonc,user_limits.db,user_limits.conf} hysteria/config/{hysteria.yaml,user_limits.db,user_limits.conf}
	docker() { :; }
	trusted_root_quota_deployment() { :; }
	trusted_root_hysteria_quota_deployment() { :; }
	scheduled_xray_container() { echo xray >>probes; }
	scheduled_hysteria_container() { echo hysteria >>probes; return 1; }
	if prepare_scheduled_quota_check "$PWD" 2>errors; then fail 'Skipped failing Hysteria probe'; fi
	[[ $(cat probes) == $'xray\nhysteria' ]]
	grep -q 'Hysteria 2' errors
	scheduled_hysteria_container() { :; }
	prepare_scheduled_quota_check "$PWD"
	[[ $(quota_scheduler_account "$PWD") == "$(id -un)" ]]
	if [[ $EUID == 0 ]]; then
		trusted_root_hysteria_quota_deployment() { return 1; }
		if quota_scheduler_account "$PWD" 2>errors; then fail 'Ignored untrusted Hysteria settings'; fi
		quota_data_dir=hysteria/config
		if check_and_apply_xray_quotas 2>errors; then fail 'Accepted unsafe Hysteria settings'; fi
		grep -q 'Hysteria 2' errors
	fi
	stat() { if [[ ${*: -1} == */xray ]]; then echo 1001; else echo 1002; fi; }
	if quota_scheduler_account "$PWD" 2>errors; then fail 'Accepted mixed owners'; fi
	grep -q 'different owners' errors
)

# Redirect privileged operations to fixture files and simulated services.
trusted_root_quota_directory() { [[ -d "$1" ]]; }
root_owned_quota_path() { [[ -e "$1" && ! -L "$1" ]]; }
quota_scheduler_account() { id -un; }
quota_scheduler_probe_as() {
	[[ "$1" == "$(id -un)" && "$2" == "$deployment" ]] || return 1
	[[ -f "$XRAY_QUOTA_RUNNER" ]] || return 1
	printf 'probe\n' >>"$fixture/activity"
}
install_quota_scheduler_file() {
	if [[ "$2" == "$XRAY_QUOTA_CRON_FILE" && -f "$fixture/fail-cron-write" ]]; then
		rm "$fixture/fail-cron-write"
		return 1
	fi
	printf 'install %s\n' "${2##*/}" >>"$fixture/activity"
	cp -- "$1" "$2" && chmod "$3" "$2"
}

systemd_available() { return 0; }
systemctl() {
	local action=$1 unit=${*: -1}
	shift
	case "$action" in
	is-enabled)
		if [[ -f "$fixture/services/$unit.enabled" ]]; then
			[[ "$1" == --quiet ]] || echo enabled
			return 0
		fi
		[[ "$1" == --quiet ]] || echo disabled
		return 1
		;;
	is-active)
		[[ -f "$fixture/services/$unit.active" ]]
		return
		;;
	esac

	printf '%s %s\n' "$action" "$*" >>"$fixture/activity"
	case "$action" in
	enable) touch "$fixture/services/$unit.enabled" ;;
	disable)
		rm -f "$fixture/services/$unit.enabled"
		if [[ "$1" == --now ]]; then rm -f "$fixture/services/$unit.active"; fi
		;;
	restart)
		if [[ -f "$fixture/fail-restart" ]]; then
			rm "$fixture/fail-restart"
			return 1
		fi
		touch "$fixture/services/$unit.active"
		;;
	start) touch "$fixture/services/$unit.active" ;;
	stop) rm -f "$fixture/services/$unit.active" ;;
	daemon-reload) : ;;
	*) fail "Unexpected systemctl action $action" ;;
	esac
}

cat >"$fixture/bin/crontab" <<'EOF'
#!/bin/sh
user=$(id -un)
if [ "$1" = "-u" ]; then user=$2; shift 2; fi
path="$QUOTA_TEST_SPOOL/$user"
if [ "$1" = "-l" ]; then
	if [ -f "$path" ]; then cat "$path"; exit; fi
	printf 'no crontab for %s\n' "$user" >&2
	exit 1
fi
cp -- "$1" "$path"
EOF
chmod +x "$fixture/bin/crontab"
export PATH="$fixture/bin:$PATH"
account=$(id -un)
personal="$QUOTA_TEST_SPOOL/$account"

touch "$fixture/services/cron.service.active"
printf '%s\n' '15 * * * * housekeeping --quota-check' >"$personal"
: >"$fixture/activity"

show_xray_quota_auto_check_status >"$fixture/status"
grep -Fq 'Automatic checks: no enabled systemd or cron job found.' "$fixture/status"
[[ ! -s "$fixture/activity" ]]

# Failure while starting the service leaves no partially configured job.
touch "$fixture/fail-restart"
if configure_xray_quota_auto_check <<<$'1\n2' >/dev/null 2>&1; then fail 'Expected systemd failure'; fi
[[ ! -e "$PROXY_QUOTA_SERVICE_FILE" && ! -e "$XRAY_QUOTA_RUNNER" ]]
[[ ! -e "$fixture/services/proxy-quota-check.service.enabled" ]]

configure_xray_quota_auto_check <<<$'1\n2'
(
	cd "$fixture"
	disable_deleted_deployment_scheduler
	[[ -e "$PROXY_QUOTA_SERVICE_FILE" ]]
)
grep -Fxq "WorkingDirectory=${deployment//%/%%}/." "$PROXY_QUOTA_SERVICE_FILE"
grep -Fxq "ExecStart=/bin/bash $XRAY_QUOTA_RUNNER --quota-scheduled-daemon 120" "$PROXY_QUOTA_SERVICE_FILE"
show_xray_quota_auto_check_status >"$fixture/status"
grep -Fq 'Systemd service proxy-quota-check.service installed, enablement enabled, running yes, every 2 minutes' "$fixture/status"
[[ -f "$fixture/services/proxy-quota-check.service.active" && ! -e "$XRAY_QUOTA_CRON_FILE" ]]
grep -Fxq '15 * * * * housekeeping --quota-check' "$personal"

cp "$PROXY_QUOTA_SERVICE_FILE" "$fixture/active-service"
touch "$fixture/fail-cron-write"
if configure_xray_quota_auto_check <<<$'2\n' >/dev/null 2>&1; then fail 'Expected cron setup failure'; fi
cmp "$PROXY_QUOTA_SERVICE_FILE" "$fixture/active-service"
[[ -f "$fixture/services/proxy-quota-check.service.active" && ! -e "$XRAY_QUOTA_CRON_STATE" ]]

# Cron reads the deployment path from the root-owned registration.
configure_xray_quota_auto_check <<<$'2\n'
read_quota_cron_state
[[ "$cron_scope" == system && "$cron_account" == "$account" && "$cron_deployment" == "$deployment" ]]
(
	mkdir -p hysteria/config
	touch xray/user_limits.db hysteria/config/user_limits.db
	prepare_scheduled_quota_check() { [[ "$1" == "$deployment" ]]; }
	check_and_apply_xray_quotas() { [[ "$1" == quiet ]] && printf '%s\n' "$quota_data_dir"; }
	[[ "$(main --quota-scheduled-cron)" == $'xray\nhysteria/config' ]]
	rm xray/user_limits.db
	[[ "$(main --quota-scheduled-cron)" == hysteria/config ]]
	touch xray/user_limits.db
	rm hysteria/config/user_limits.db
	[[ "$(main --quota-scheduled-cron)" == xray ]]
)
grep -q '^\*/2 \* \* \* \* .*--quota-scheduled-cron' "$XRAY_QUOTA_CRON_FILE"
if grep -Fq "$deployment" "$XRAY_QUOTA_CRON_FILE"; then fail 'Embedded the deployment path in the cron command'; fi
[[ ! -e "$PROXY_QUOTA_SERVICE_FILE" && ! -f "$fixture/services/proxy-quota-check.service.active" ]]

(
	mkdir "$fixture/other"
	cd "$fixture/other"
	disable_deleted_deployment_scheduler
	[[ -e "$XRAY_QUOTA_CRON_STATE" && -e "$XRAY_QUOTA_CRON_FILE" ]]
)

# A verified-update runner refresh on a cron-only deployment keeps its job.
printf 'new runner from a verified update\n' >"$fixture/verified"
cp "$XRAY_QUOTA_CRON_FILE" "$fixture/active-cron"
refresh_verified_quota_runner "$fixture/verified"
cmp "$XRAY_QUOTA_RUNNER" "$fixture/verified"
cmp "$XRAY_QUOTA_CRON_FILE" "$fixture/active-cron"

# The personal crontab fallback replaces only entries marked for proxy-sh.
apply_quota_scheduler disabled
rmdir "${XRAY_QUOTA_CRON_FILE%/*}"
apply_quota_scheduler cron '*/5 * * * *' "$deployment"
read_quota_cron_state
[[ "$cron_scope" == personal && "$cron_deployment" == "$deployment" ]]
grep -q '^\*/5 \* \* \* \* PATH=.*--quota-scheduled-cron' "$personal"
grep -Fxq '15 * * * * housekeeping --quota-check' "$personal"
(
	read_visible_quota_crontab() { return 1; }
	show_xray_quota_auto_check_status >"$fixture/status"
	grep -q 'Status is incomplete' "$fixture/status"
	if grep -q 'no enabled' "$fixture/status"; then fail 'Misreported hidden cron'; fi
)
disable_deleted_deployment_scheduler
[[ -e "$XRAY_QUOTA_CRON_STATE" ]]
rm xray/user_limits.db
disable_deleted_deployment_scheduler
[[ ! -e "$XRAY_QUOTA_CRON_STATE" && ! -d "$XRAY_QUOTA_SCHEDULER_LOCK" ]]
grep -Fxq '15 * * * * housekeeping --quota-check' "$personal"
(
	rm -f xray/user_limits.db
	touch hysteria/config/user_limits.db
	show_xray_quota_auto_check_status >"$fixture/status"
	grep -Fq 'Hysteria 2 quotas configured in this deployment' "$fixture/status"
	grep -Fq 'Automatic checks: no enabled systemd or cron job found.' "$fixture/status"
)

rm hysteria/config/user_limits.db
apply_quota_scheduler systemd 60 "$deployment"
disable_deleted_deployment_scheduler
[[ ! -e "$PROXY_QUOTA_SERVICE_FILE" ]]
(
	apply_quota_scheduler() { fail 'Unexpected scheduler disable'; }
	cd "$fixture/other"
	delete_xray
	delete_hysteria
	mkdir hysteria
	delete_container() {
		if flock -n "$2" true; then fail 'Hysteria deletion did not hold the quota lock'; fi
		rmdir "$2"
	}
	delete_hysteria
)

echo 'Quota scheduler regression tests passed.'
