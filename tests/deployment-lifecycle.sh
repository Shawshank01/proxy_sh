#!/usr/bin/env bash
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
source "$repo/proxy.sh"
fixture=$(mktemp -d)
trap 'cleanup_script_tmp_dir; rm -rf -- "$fixture"' EXIT
SUDO=""
DOCKER_COMPOSE_CMD=(docker compose)
mkdir "$fixture/bin"
export PATH="$fixture/bin:$PATH"

cat >"$fixture/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail

case "$1" in
ps)
	if [[ "$2" == -q && $(cat running 2>/dev/null || true) != true ]]; then exit 0; fi
	[[ ! -s image && ! -s ../image ]] || echo fixture-container
	;;
pull)
	if [[ "${PWD##*/}" == hysteria || "${PWD##*/}" == shadowsocks || "${PWD##*/}" == xray ]]; then cd ..; fi
	printf 'pull %s\n' "$2" >>events
	;;
image)
	echo sha256:new
	;;
run)
	if [[ "$*" == *x25519* ]]; then
		printf 'PrivateKey: fixture-private-key\nPassword: fixture-public-key\n'
	else
		while [[ "$1" != -v ]]; do shift; done
		jq -e '.inbounds[0].streamSettings.realitySettings.privateKey == "fixture-private-key"' "${2%%:*}" >/dev/null
		printf 'validate\n' >>../events
		if [[ -e ../concurrent-install ]]; then
			mkdir ../xray
			printf 'existing config\n' >../xray/server.jsonc
		fi
		echo 'Xray validation banner'
		[[ ! -e ../reject-config ]] || { echo 'invalid fixture config'; exit 1; }
	fi
	;;
compose)
	if [[ "$*" == 'compose up --help' ]]; then
		echo '  --pull string'
	elif [[ "$*" == *' rm --stop --force '* ]]; then
		printf 'rm %s\n' "${@: -1}" >>../events
		rm -f ../image ../running
	else
		[[ "$*" == *' -f - up '* && "$*" == *' --pull never '* ]]
		service=${@: -1}
		image=$(awk -F'"' '/image:/ { print $2 }')
		printf 'up %s %s\n' "$service" "$image" >>../events
		printf '%s\n' "$image" >../image
		if [[ "$image" == sha256:new && -e ../fail-compose ]]; then exit 1; fi
		if [[ "$*" == *'--no-start'* || ("$image" == sha256:new && -e ../fail-start) ]]; then
			echo false >../running
		else
			echo true >../running
		fi
	fi
	;;
inspect)
	# Read the fixture state from the deployment root or a service directory.
	[[ -e image ]] || cd ..
	image=$(cat image)
	running=$(cat running)
	status=exited
	[[ "$running" != true ]] || status=running
	case "$*" in
	*State.StartedAt*) printf '%s %s %s\n' "$image" "$status" '2026-01-01T00:00:00Z' ;;
	*RestartCount*) printf '%s %s 0 none\n' "$image" "$status" ;;
	*) printf '%s %s\n' "$image" "$running" ;;
	esac
	;;
logs)
	[[ ! -e fail-readiness || "$(cat image)" != sha256:new ]] || exit 0
	echo 'server up and running'
	;;
exec)
	if [[ "$*" == 'exec hysteria hysteria version' ]]; then
		[[ "$(cat image running)" == $'sha256:new\ntrue' && ! -e fail-version-query ]]
		printf 'Hysteria 2 banner\nVersion:\tv2.14.0\nBuildType:\trelease\n'
	elif [[ "$*" == 'exec ssserver ssserver --version' ]]; then
		[[ "$(cat image running)" == $'sha256:new\ntrue' && ! -e fail-version-query ]]
		echo 'shadowsocks 1.23.5'
	elif [[ "$*" == 'exec xray_server xray version' ]]; then
		[[ "$(cat image running)" == $'sha256:new\ntrue' && ! -e fail-version-query ]]
		printf 'Xray 26.11.9 (Xray, Penetrates Everything.) Custom (go1.27.4 linux/amd64)\nA unified platform for anti-censorship.\n'
	else
		[[ "$*" == *'xray api statsquery'* ]]
	fi
	;;
*) exit 1 ;;
esac
DOCKER
chmod +x "$fixture/bin/docker"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

new_case() {
	mkdir "$fixture/$1"
	cd "$fixture/$1"
}

(
	cd "$fixture"
	docker() { fail 'Unexpected TLS probe'; }
	if prompt_reality_target <<<$'baidu.com.\nn' >warning; then fail 'Accepted declined target'; fi
	grep -q 'appears to be a Chinese' warning
)

prompt_reality_target() {
	REALITY_TARGET=example.org:443
	REALITY_SERVER_NAMES=(example.org)
}

prompt_install_quota_scheduler() { :; }
sleep() { :; }

run_xray_install() {
	install_xray >output 2>&1 <<EOF

n


proxy.example.org
${2-fixture}
$1
EOF
}

assert_no_stage() {
	[[ -z "$(find . -name "$1" -print)" ]] || fail 'Staging files were left behind'
}

new_case xray-cancel
run_xray_install n
[[ ! -e xray ]]
assert_no_stage '.xray.*'

new_case xray-invalid-config
: >reject-config
if run_xray_install y; then fail 'Xray installed a rejected config'; fi
[[ ! -e xray ]]
grep -Fxq validate events
grep -Fxq "invalid fixture config" output
assert_no_stage '.xray.*'

new_case xray-concurrent-install
: >concurrent-install
if run_xray_install y; then fail 'Xray replaced a concurrently created deployment'; fi
grep -Fxq 'existing config' xray/server.jsonc
assert_no_stage '.xray.*'

new_case xray-failed-start
: >fail-start
if run_xray_install y; then fail 'Xray reported success for a stopped container'; fi
grep -Fq 'Restore deployment from existing config' output
[[ -s xray/server.jsonc && -s xray/vless_links.txt && -s xray/user_limits.db ]]
if grep -Eq 'fixture-private-key|vless://' output; then fail 'Credentials printed on failed startup'; fi

new_case xray-success
run_xray_install y ""
grep -q '#xray-.' xray/vless_links.txt
[[ "$(stat -c %a xray/server.jsonc)" == 600 ]]
grep -Fq 'Xray is running' output
grep -q '^vless://' output
if grep -Fq fixture-private-key output; then fail 'Xray printed its private key'; fi
cp xray/server.jsonc before.jsonc
if run_xray_install n; then fail 'Reinstall overwrote Xray'; fi
cmp before.jsonc xray/server.jsonc
assert_no_stage '.xray.*'

checkpoint_proxy_quota_usage() { :; }
(
	cp xray/server.jsonc original
	cp xray/vless_links.txt links
	container_running=true
	docker() {
		[[ $1 == inspect ]] || return 1
		case "$*" in
		*State.Running*) echo "sha256:pinned $container_running" ;;
		*) echo sha256:pinned ;;
		esac
	}
	prompt_reality_target() {
		[[ $1 == sha256:pinned ]] || return 1
		REALITY_TARGET=changed.org:443
		REALITY_SERVER_NAMES=(changed.org)
	}
	validate_xray_config() {
		[[ $1 == sha256:pinned ]] && grep -q changed.org "$2" && [[ -e valid ]]
	}
	reload_xray_container() { echo reload >>restarts; wait_for_xray_image "$3" xray/server.jsonc; }
	wait_for_xray_image() {
		[[ "$1" == sha256:pinned ]] && { [[ -e ready ]] || cmp -s original "$2"; }
	}
	if change_xray_reality_target >output 2>&1; then fail 'Applied invalid Reality target'; fi
	[[ ! -e restarts ]]
	cmp original xray/server.jsonc
	touch valid
	if change_xray_reality_target >output 2>&1; then fail 'Ignored failed readiness'; fi
	[[ $(wc -l <restarts) -eq 2 ]]
	cmp original xray/server.jsonc
	cmp links xray/vless_links.txt
	(
		container_running=false
		checkpoint_proxy_quota_usage() { echo checkpoint >>unexpected; }
		reload_xray_container() { echo restart >>unexpected; }
		wait_for_xray_image() { echo wait >>unexpected; return 1; }
		change_xray_reality_target >output 2>&1
		[[ ! -e unexpected ]]
		grep -q 'next start' output
		grep -q changed.org xray/server.jsonc
		grep -q 'sni=changed.org' xray/vless_links.txt
		cp original xray/server.jsonc
		cp links xray/vless_links.txt
	)
	touch ready
	change_xray_reality_target >output 2>&1
	grep -q changed.org xray/vless_links.txt
	cp original xray/server.jsonc
	cp links xray/vless_links.txt
)
cp -p xray/docker-compose.yml before.yml
echo sha256:old >image
: >fail-start
if change_xray_image "${XRAY_DOCKER_IMAGE%:*}:test" 1 >output 2>&1; then
	fail 'Xray reported success for a failed image change'
fi
cmp before.yml xray/docker-compose.yml
[[ "$(cat image running)" == $'sha256:old\ntrue' ]]
assert_no_stage '.update.*'

rm fail-start
update_xray >output 2>&1
if grep -Fq "Xray validation banner" output; then fail "Leaked validation banner"; fi
grep -Fxq 'Xray version: 26.11.9' output
update_xray >output 2>&1
grep -Fq 'already running the requested image and configuration' output
grep -Fxq 'Xray version: 26.11.9' output
: >fail-version-query
update_xray >output 2>&1
grep -Fq 'Could not read the running Xray version.' output

setup_hysteria() {
	mkdir -p hysteria/config
	cat >hysteria/docker-compose.yml <<EOF
services:
  hysteria:
    image: tobyxdd/hysteria:$1
  certbot:
    image: certbot/certbot:v5.10.0
EOF
	cp -p hysteria/docker-compose.yml before.yml
	printf 'trafficStats:\n  listen: "127.0.0.1:10087"\n  secret: "%064d"\n' 1 >hysteria/config/hysteria.yaml
	echo sha256:old >image
	echo true >running
}

sample_hysteria_traffic() {
	[[ ${hysteria_quota_locked:-0} == 1 ]] || return 1
	printf 'checkpoint\n' >>events
	[[ ! -e fail-checkpoint ]]
}

new_case hysteria-failed-latest
setup_hysteria latest
: >fail-readiness
if update_hysteria >output 2>&1; then fail 'Hysteria 2 reported a failed image as ready'; fi
cmp before.yml hysteria/docker-compose.yml
[[ "$(cat image running)" == $'sha256:old\ntrue' ]]
[[ "$(cat events)" == $'pull tobyxdd/hysteria:latest\ncheckpoint\nup hysteria sha256:new\nup hysteria sha256:old' ]]
assert_no_stage '.update.*'

new_case hysteria-failed-version
setup_hysteria v2.0.0
: >fail-readiness
if change_container_version >output 2>&1 <<<$'2\nv2.1.0'; then fail 'Failed Hysteria 2 version change succeeded'; fi
cmp before.yml hysteria/docker-compose.yml
[[ "$(cat image running)" == $'sha256:old\ntrue' ]]

new_case hysteria-stopped-rollback
setup_hysteria v2.0.0
echo false >running
: >fail-readiness
if update_hysteria >output 2>&1; then fail 'Failed Hysteria 2 update succeeded'; fi
cmp before.yml hysteria/docker-compose.yml
[[ "$(cat image running)" == $'sha256:old\nfalse' ]]
if grep -Fxq checkpoint events; then fail 'Checkpoint attempted for stopped Hysteria 2'; fi

new_case hysteria-missing-rollback
setup_hysteria v2.0.0
rm -f image running
: >fail-readiness
if change_container_version >output 2>&1 <<<$'2\nv2.1.0'; then fail 'Failed Hysteria 2 deployment succeeded'; fi
cmp before.yml hysteria/docker-compose.yml
[[ ! -e image ]]
grep -Fxq 'rm hysteria' events

new_case hysteria-failed-checkpoint
setup_hysteria v2.0.0
: >fail-checkpoint
if update_hysteria >output 2>&1; then fail 'Hysteria 2 updated without a traffic checkpoint'; fi
cmp before.yml hysteria/docker-compose.yml
[[ "$(cat image running)" == $'sha256:old\ntrue' ]]
if grep -q '^up ' events; then fail 'Hysteria 2 restarted after a failed traffic checkpoint'; fi

new_case hysteria-success
setup_hysteria v2.0.0
update_hysteria >output 2>&1
grep -Fxq 'Hysteria 2 version: v2.14.0' output
grep -Fq 'image: tobyxdd/hysteria:latest' hysteria/docker-compose.yml
grep -Fq 'image: certbot/certbot:v5.10.0' hysteria/docker-compose.yml
[[ "$(cat image running)" == $'sha256:new\ntrue' ]]
assert_no_stage '.update.*'

new_case hysteria-current
setup_hysteria latest
echo sha256:new >image
update_hysteria >output 2>&1
grep -Fq 'already running the requested image and configuration' output
grep -Fxq 'Hysteria 2 version: v2.14.0' output
[[ "$(cat events)" == 'pull tobyxdd/hysteria:latest' ]]

: >fail-version-query
update_hysteria >output 2>&1
grep -Fq 'Could not read the running Hysteria 2 version.' output

new_case shadowsocks
(
	umask 022
	input=$'1\n12345\nn\nuser1\nexample.org\ntest'
	install_shadowsocks <<<"$input"$'\nn' >output
	grep -Fq 'No configuration was saved.' output
	[[ ! -e shadowsocks ]]
	if grep -Eq '"password"|ss://' output; then fail 'Printed Shadowsocks credentials before confirmation'; fi
	assert_no_stage '.shadowsocks.*'
	echo existing >image
	if install_shadowsocks <<<"$input"$'\ny' >output 2>&1; then fail 'Ignored existing ssserver'; fi
	grep -q 'ssserver container already exists' output
	: >image
	docker() { :; }
	echo sha256:new >image
	echo false >running
	if install_shadowsocks <<<"$input"$'\ny' >output 2>&1; then fail 'Accepted stopped ssserver'; fi
	[[ -s shadowsocks/ss_links.txt ]]
	if grep -Eq '"password"|ss://' output; then fail 'Printed credentials on failed startup'; fi
	mv shadowsocks failed-install
	echo true >running
	install_shadowsocks <<<"$input"$'\ny' >output
	for file in shadowsocks/{server.json,docker-compose.yml,ss_links.txt}; do
		[[ $(stat -c %a "$file") == 600 ]]
	done
	cp shadowsocks/server.json original
	if install_shadowsocks <<<"$input"$'\ny' >output 2>&1; then fail 'Reinstalled Shadowsocks'; fi
	cmp original shadowsocks/server.json
)

(
	cd "$fixture/shadowsocks"
	cp shadowsocks/docker-compose.yml before.yml
	echo sha256:old >image
	touch fail-compose
	if update_shadowsocks >output 2>&1; then fail 'Ignored Compose failure'; fi
	[[ $(cat image running) == $'sha256:old\ntrue' ]]
	cmp before.yml shadowsocks/docker-compose.yml
	rm fail-compose
	touch fail-start
	for previous in true false; do
		echo sha256:old >image
		echo "$previous" >running
		if update_shadowsocks >output 2>&1; then fail 'Ignored failed Shadowsocks readiness'; fi
		[[ $(cat image) == sha256:old && $(cat running) == "$previous" ]]
		if change_container_version <<<$'3\nv1.2.3' >output 2>&1; then fail 'Accepted broken Shadowsocks version'; fi
		[[ $(cat image) == sha256:old && $(cat running) == "$previous" ]]
		cmp before.yml shadowsocks/docker-compose.yml
		assert_no_stage '.update.*'
	done
	rm image running
	if change_container_version <<<$'3\nv1.2.3' >output 2>&1; then fail 'Accepted broken initial version'; fi
	[[ ! -e image && ! -e running ]]
	rm fail-start
	change_container_version <<<$'3\nv1.2.3' >output 2>&1
	grep -Fq ':v1.2.3' shadowsocks/docker-compose.yml
	grep -Fxq 'Shadowsocks version: 1.23.5' output
	update_shadowsocks >output 2>&1
	grep -Fxq 'Shadowsocks version: 1.23.5' output
	cmp before.yml shadowsocks/docker-compose.yml
	update_shadowsocks >output 2>&1
	grep -Fq 'already running' output
	grep -Fxq 'Shadowsocks version: 1.23.5' output
	touch fail-version-query
	update_shadowsocks >output 2>&1
	grep -Fq 'Could not read the running Shadowsocks version' output
	rm fail-version-query
)

new_case xray-empty-key
(
	mkdir xray
	: >xray/user_limits.db
	echo '{"inbounds":[{"protocol":"vless","streamSettings":{"realitySettings":{"serverNames":["example.org"],"privateKey":""},"xhttpSettings":{"path":"/abc"}}}]}' >xray/server.jsonc
	generate_uuid() { echo fixture; }
	docker() { [[ $1 == ps ]]; }
	read_proxy_quota_timezone() { echo UTC; }
	apply_xray_quota_client_update() { echo "$1" >xray/user_limits.db; }
	add_xray_user <<<$'n\nbad/path\nexample.org\ntest' >output 2>errors
	grep -q 'Server address' errors
	grep -q 'could not generate a link' errors
	grep -q '|fixture|' xray/user_limits.db
)

new_case hysteria-existing-container
(
	docker() {
		[[ "$*" == 'ps -a -q -f name=^/hysteria$' ]] || return 1
		echo stopped-container
	}
	if install_hysteria <<<0 >output 2>errors; then fail 'Ignored existing Hysteria container'; fi
	grep -q 'Hysteria 2 container already exists' errors
	[[ ! -s output && ! -e hysteria ]]
	assert_no_stage '.hysteria.*'
)

new_case hysteria-invalid-limit
(
	docker() { :; }
	wait_for_hysteria() { :; }
	install_hysteria <<<$'1\nexample.org\n443\nn\n0\n100\n100\nn\n1\ny\nbad\n0\ny' >output 2>errors
	grep -q 'Enter a whole number' errors
	[[ $(wc -l <hysteria/config/auth-users) -eq 1 ]]
	[[ $(grep -vc '^#' hysteria/config/user_limits.db) -eq 1 ]]
	grep -q '^user1|user1|0|' hysteria/config/user_limits.db
)

new_case hysteria-file-checkpoint
(
	setup_hysteria latest
	scheduled_hysteria_container() { echo hysteria; }
	docker() { echo true; }
	mkdir -p work/next
	echo changed >work/next/hysteria.yaml
	cp hysteria/config/hysteria.yaml original
	touch fail-checkpoint
	for state in missing empty populated; do
		case $state in
		empty) : >hysteria/config/user_limits.db ;;
		populated) printf '# quota-sample|hysteria-total|1\nuser1|user1|0|1|1|2|0|0|active\n' >hysteria/config/user_limits.db ;;
		esac
		: >events
		if with_hysteria_quota_lock apply_hysteria_file_update hysteria/config work bandwidth hysteria.yaml >output 2>&1; then
			fail "Restart allowed after failed checkpoint ($state)"
		fi
		[[ $(cat events) == checkpoint ]]
		grep -q 'update cancelled' output
		if [[ $state == populated ]]; then grep -q 'Could not sample traffic' output; fi
		cmp original hysteria/config/hysteria.yaml
	done
)

(
	cd "$fixture/shadowsocks"
	reload_shadowsocks_container() { echo reload >>restarts; }
	add_shadowsocks_user <<<$'invalid/path\nexample.org\nremarks' >output 2>errors
	grep -q 'Server address' errors
	grep -q 'ss://.*@example.org:' output
	[[ $(cat restarts) == reload ]]
	for tag in '"latest"' "v'1" 'v\1'; do
		if change_container_version <<<"3"$'\n'"$tag" >output 2>&1; then fail 'Accepted quoted version'; fi
	done
	change_container_version <<<$'3\n  latest  ' >output
	grep -Fq "$SS_DOCKER_IMAGE" shadowsocks/docker-compose.yml
	grep -Fxq 'Shadowsocks version: 1.23.5' output
	cp shadowsocks/server.json before-cancel
	remove_shadowsocks_user <<<0 >output
	grep -Fq '0) Cancel' output
	cmp before-cancel shadowsocks/server.json
	[[ $(cat restarts) == reload ]]
	run_main_menu <<<9 >output
	grep -q '0) Back' output
	run_main_menu <<<$'9\n0' >output
	if grep -q 'Invalid choice' output; then fail 'Delete menu rejected Back'; fi
)

(
	cd "$fixture/hysteria-invalid-limit"
	quota_data_dir=hysteria/config
	auth=hysteria/config/auth-users
	awk -F'|' 'NF != 2 {exit 1}' "$auth"
	sed -i 's/$/|123/' "$auth"
	change_proxy_user_limit <<<$'1\n25' >output 2>&1
	awk -F'|' 'NF != 2 {exit 1}' "$auth"
	grep -q '^user1|user1|25|' hysteria/config/user_limits.db
	change_proxy_user_billing_cycle <<<$'y\n2\n15\n25:61\n15:30\nn' >output 2>errors
	grep -q '24-hour' errors
	anchor=$(get_quota_db_records | cut -d'|' -f4)
	[[ $(date -u -d "@$anchor" '+%d %H:%M') == '15 15:30' ]]
)

new_case offline-edits
(
	cp -R "$fixture/xray-success/xray" .
	cp -R "$fixture/shadowsocks/shadowsocks" .
	docker() {
		if [[ $1 == ps ]]; then
			[[ $2 == -q && $3 == -f ]] || return 1
			[[ $mode != error ]] || return 1
			if [[ $mode == running ]]; then echo fixture-container; fi
		else
			echo "$*" >>"$fixture/offline-edits/actions"
		fi
	}
	for mode in stopped absent; do
		add_xray_user <<<$'n\n' >output
		[[ $(get_quota_db_records | wc -l) -eq 2 ]]
		remove_xray_user <<<2 >output 2>&1
		[[ $(get_quota_db_records | wc -l) -eq 1 ]]
		count=$(jq '.users | length' shadowsocks/server.json)
		add_shadowsocks_user <<<'' >output
		[[ $(jq '.users | length' shadowsocks/server.json) -eq $((count + 1)) ]]
		remove_shadowsocks_user <<<$((count + 1)) >output
		[[ $(jq '.users | length' shadowsocks/server.json) -eq $count ]]
	done
	[[ ! -e actions ]]
	mode=error
	cp shadowsocks/server.json original
	if add_shadowsocks_user <<<'' >output 2>&1; then fail 'Ignored failed container lookup'; fi
	cmp original shadowsocks/server.json
	mode=running
	wait_for_proxy_image() { echo "ready $1" >>../actions; }
	reload_xray_container >output
	reload_shadowsocks_container >output
	[[ $(cat actions) == $'compose restart xray\nready xray\ncompose restart ssserver\nready ssserver' ]]
)

new_case restore-proxies
(
	cp -R "$fixture/xray-success/xray" .
	cp -R "$fixture/shadowsocks/shadowsocks" .
	restore_deployment <<<0 >output
	grep -q 'Hysteria 2 configuration not found' output
	cp -R "$fixture/hysteria-invalid-limit/hysteria" .
	restore_deployment <<<0 >output
	for file in docker-compose.yml config/hysteria.yaml hysteria_links.txt; do
		grep -Fxq "  - hysteria/$file" output
	done
	docker() {
		case $1 in
		ps) if [[ $mode != absent ]]; then echo fixture; fi ;;
		inspect) echo false ;;
		compose) echo "$*" >>../actions ;;
		esac
	}
	echo sha256:new >image
	for proxy in xray shadowsocks; do
		: >actions
		for mode in stopped absent; do
			echo true >running
			"restore_$proxy" >output
			grep -Eq '^(ss|vless)://' output
		done
		[[ $(cat actions) == $'compose start\ncompose up -d' ]]
		echo false >running
		if "restore_$proxy" >output 2>&1; then fail "Restored unready $proxy"; fi
		if grep -Eq '^(ss|vless)://' output; then fail "Printed links for unready $proxy"; fi
	done
)

new_case restore-hysteria
(
	mkdir hysteria
	docker() {
		case $1 in
		ps) if [[ $state != absent ]]; then echo existing; fi ;;
		inspect) echo "$state" ;;
		compose) echo "$*" >>"$fixture/actions" ;;
		esac
	}
	wait_for_hysteria() { echo ready >>"$fixture/actions"; }
	show_hysteria_links() { :; }
	for state in true false absent; do restore_hysteria >output; done
	[[ $(cat "$fixture/actions") == $'compose start\nready\ncompose up -d\nready' ]]
)

new_case acme-cleanup
(
	mkdir -p hysteria/{acme,acme-ip}/nested
	SUDO=fixture_sudo
	fixture_sudo() {
		if [[ $1 == rm ]]; then
			echo "${*: -1}" >>"$fixture/removed"
			"$@"
		fi
		return 0
	}
	delete_container 'Hysteria 2' hysteria >output
	[[ $(cat "$fixture/removed") == $'hysteria/acme\nhysteria/acme-ip' ]]
	[[ ! -e hysteria ]]
)

new_case signed-update
(
	signed=0123456789012345678901234567890123456789
	curl() {
		case ${*: -1} in
		*'commits?sha=main&path=proxy.sh.sig&per_page=1') printf '[{"sha":"%s"}]\n' "$signed" ;;
		*/"$signed"/proxy.sh) echo 'SCRIPT_VERSION="99.0.0"' ;;
		*) return 1 ;;
		esac
	}
	perform_script_update() { echo "$1" >requested; }
	update_script <<<y >output
	[[ $(cat requested) == "$signed" ]]
)

echo 'Deployment lifecycle regression tests passed.'
