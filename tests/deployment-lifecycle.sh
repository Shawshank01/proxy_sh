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
	[[ ! -s image && ! -s ../image ]] || echo fixture-container
	;;
pull)
	if [[ "${PWD##*/}" == hysteria || "${PWD##*/}" == xray ]]; then cd ..; fi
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
		[[ ! -e ../reject-config ]]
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
		if [[ "$*" == *'--no-start'* || ("$image" == sha256:new && -e ../fail-start) ]]; then
			echo false >../running
		else
			echo true >../running
		fi
	fi
	;;
inspect)
	# Hysteria checks startup from the deployment's parent, Xray from its directory.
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
fixture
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
run_xray_install y
[[ "$(stat -c %a xray/server.jsonc)" == 600 ]]
grep -Fq 'Xray is running' output
grep -q '^vless://' output
if grep -Fq fixture-private-key output; then fail 'Xray printed its private key'; fi
cp xray/server.jsonc before.jsonc
if run_xray_install n; then fail 'Reinstall overwrote Xray'; fi
cmp before.jsonc xray/server.jsonc
assert_no_stage '.xray.*'

checkpoint_xray_quota_usage() { :; }
cp -p xray/docker-compose.yml before.yml
echo sha256:old >image
: >fail-start
if change_xray_image "${XRAY_DOCKER_IMAGE%:*}:test" 1 >output 2>&1; then
	fail 'Xray reported success for a failed image change'
fi
cmp before.yml xray/docker-compose.yml
[[ "$(cat image running)" == $'sha256:old\ntrue' ]]
assert_no_stage '.update.*'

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
	[[ ! -e shadowsocks ]]
	assert_no_stage '.shadowsocks.*'
	echo existing >image
	if install_shadowsocks <<<"$input"$'\ny' >output 2>&1; then fail 'Ignored existing ssserver'; fi
	grep -q 'ssserver container already exists' output
	: >image
	docker() { :; }
	install_shadowsocks <<<"$input"$'\ny' >output
	for file in shadowsocks/{server.json,docker-compose.yml,ss_links.txt}; do
		[[ $(stat -c %a "$file") == 600 ]]
	done
	cp shadowsocks/server.json original
	if install_shadowsocks <<<"$input"$'\ny' >output 2>&1; then fail 'Reinstalled Shadowsocks'; fi
	cmp original shadowsocks/server.json
)

new_case xray-empty-key
(
	mkdir xray
	: >xray/user_limits.db
	echo '{"inbounds":[{"protocol":"vless","streamSettings":{"realitySettings":{"serverNames":["example.org"],"privateKey":""},"xhttpSettings":{"path":"/abc"}}}]}' >xray/server.jsonc
	generate_uuid() { echo fixture; }
	read_xray_quota_timezone() { echo UTC; }
	apply_xray_quota_client_update() { echo "$1" >xray/user_limits.db; }
	add_xray_user <<<$'n\nexample.org\ntest' >output
	grep -q 'could not generate a link' output
	grep -q '|fixture|' xray/user_limits.db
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
	docker() { [[ $1 == inspect ]] && echo true; }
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

echo 'Deployment lifecycle regression tests passed.'
