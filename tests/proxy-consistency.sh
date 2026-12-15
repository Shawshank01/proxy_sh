#!/usr/bin/env bash
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
source "$repo/proxy.sh"
fixture=$(mktemp -d)
trap 'cleanup_script_tmp_dir; rm -rf -- "$fixture"' EXIT
cd "$fixture"
SUDO=""
DOCKER_COMPOSE_CMD=(docker compose)
mkdir -p xray hysteria/config shadowsocks
docker() { echo "Unexpected docker call $*" >&2; return 1; }
fail() { echo "FAIL: $*" >&2; exit 1; }

(
	SCRIPT_VERSION=7.3.10
	latest_signed_revision() { echo fixture; }
	fetch_latest_script_version() { echo "$candidate"; }
	perform_script_update() { touch installed; }
	for candidate in 7.3.9 7.3.10 7.2.100; do
		auto_check_script_update <<<y >output
		update_script <<<y >>output
		[[ ! -e installed ]]
	done
	is_newer_script_version 7.3.11 7.3.9
	is_newer_script_version 8.0.0 7.99.99
)

(
	echo 'listen: ":443"' >hysteria/config/hysteria.yaml
	checkpoint_hysteria_traffic strict
	echo 'trafficStats:' >>hysteria/config/hysteria.yaml
	if checkpoint_hysteria_traffic strict 2>errors; then fail 'Accepted malformed traffic settings'; fi
	touch xray/user_limits.{db,conf}
	refresh_proxy_quota_accounting() { return 1; }
	if checkpoint_proxy_quota_usage strict 2>errors; then fail 'Accepted failed Xray checkpoint'; fi
	checkpoint_proxy_quota_usage 2>errors
)

(
	mkdir -p work/next
	echo changed >work/next/hysteria.yaml
	docker() { [[ $1 == ps ]]; }
	apply_hysteria_file_update hysteria/config work bandwidth hysteria.yaml >output
	grep -Fxq changed hysteria/config/hysteria.yaml
)

(
	touch hysteria/config/user_limits.db
	trusted_root_quota_deployment() { :; }
	trusted_root_hysteria_quota_deployment() { :; }
	scheduled_xray_container() { [[ $broken != xray ]]; }
	scheduled_hysteria_container() { [[ $broken != hysteria/config ]]; }
	_check_selected_proxy_quotas_internal() { echo "$quota_data_dir" >>checked; }
	for broken in xray hysteria/config; do
		: >checked
		prepare_quota_runtime "$PWD"
		if check_and_apply_proxy_quotas quiet 2>errors; then fail 'Ignored broken service'; fi
		grep -Fq "$broken" errors
		[[ $(wc -l <checked) == 1 && $(cat checked) != "$broken" ]]
	done
)

(
	quota_data_dir=hysteria/config
	touch hysteria/config/{user_limits.conf,quota-auth.sh}
	echo 'u|secret' >hysteria/config/auth-users
	echo 'u|u|0|1|1|2|0|0|active' >hysteria/config/user_limits.db
	echo 'hysteria2://u:secret@example.org' >hysteria/hysteria_links.txt
	docker() { echo running; }
	checkpoint_proxy_quota_usage() { :; }
	disconnect_hysteria_users() { return 1; }
	if save_hysteria_user_change remove u >output 2>&1; then fail 'Unverified removal succeeded'; fi
	grep -Fxq 'u|secret' hysteria/config/auth-users
	grep -q '^u|' hysteria/config/user_limits.db
	grep -q 'u:secret' hysteria/hysteria_links.txt
)

(
	echo '{"password":"key","method":"method","server_port":80,"users":[{"name":"bob","password":"b"}]}' >shadowsocks/server.json
	cp shadowsocks/server.json original
	echo saved >shadowsocks/ss_links.txt
	reload_shadowsocks_container() { echo reload >>reloads; }
	if with_shadowsocks_lock save_shadowsocks_user_change remove 0 '{"name":"alice","password":"a"}' 1 2>errors; then
		fail 'Removed another account after a concurrent edit'
	fi
	remove_shadowsocks_user <<<$'1\nn' >output
	cmp original shadowsocks/server.json
	[[ ! -e reloads ]]
	with_shadowsocks_lock bash -c 'if flock -n shadowsocks true; then exit 1; fi'
	mv() {
		if [[ ${*: -1} == shadowsocks/ss_links.txt ]]; then return 1; fi
		command mv "$@"
	}
	if add_shadowsocks_user <<<$'example.org\nremarks' >output 2>&1; then fail 'Ignored failed link publication'; fi
	cmp original shadowsocks/server.json
	[[ $(cat shadowsocks/ss_links.txt) == saved && $(wc -l <reloads) == 2 ]]
)

(
	echo '{"inbounds":[{"protocol":"vless","settings":{"clients":[]},"streamSettings":{"realitySettings":{"serverNames":["example.org"],"privateKey":"key","shortIds":["a"]},"xhttpSettings":{"path":"/abc"}}}]}' >xray/server.jsonc
	echo 'services:
  xray:
    image: example/xray:pinned' >xray/docker-compose.yml
	docker() {
		case $1 in
		ps) return 0 ;;
		inspect) return 1 ;;
		run) [[ $3 == example/xray:pinned ]] && echo 'Password: derived' ;;
		esac
	}
	links=$(new_xray_user_links uuid example.org user)
	[[ $links == *pbk=derived* ]]
	cp xray/server.jsonc original
	cp xray/user_limits.db original.db
	reload_xray_container() { echo reload >>xray-reloads; }
	mv() {
		if [[ ${*: -1} == xray/vless_links.txt ]]; then return 1; fi
		command mv "$@"
	}
	if apply_xray_quota_client_update 'u|uuid|0|1|1|2|0|0|active' '' add "$links" >output 2>&1; then fail 'Ignored Xray link failure'; fi
	cmp original xray/server.jsonc
	cmp original.db xray/user_limits.db
	[[ ! -e xray/vless_links.txt && $(wc -l <xray-reloads) == 2 ]]
)

(
	docker() {
		case $1 in
		ps) if [[ ! -e exited ]]; then echo running; fi ;;
		compose) echo "$*" >>"$fixture/restart-actions" ;;
		*) return 1 ;;
		esac
	}
	# A failed candidate can exit before the restore restart.
	wait_for_proxy_image() {
		if [[ ! -e ../exited ]]; then touch ../exited; return 1; fi
	}
	touch shadowsocks/docker-compose.yml
	cp shadowsocks/server.json before-rollback
	if add_shadowsocks_user <<<'' >output 2>&1; then fail 'Ignored failed readiness'; fi
	cmp before-rollback shadowsocks/server.json
	[[ $(wc -l <restart-actions) == 2 ]]
	grep -q 'Previous Shadowsocks configuration restored' output
)

echo 'Cross-proxy regression tests passed.'
