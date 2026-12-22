#!/usr/bin/env bash
# Temporary acceptance run with two real public images. Needs `stack.sh up`.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test/e2e/env.sh
source "$here/env.sh"
PANEL="https://127.0.0.1:$PANEL_PORT"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# shellcheck source=test/e2e/lib.sh
source "$here/lib.sh"
JAR="$WORK/admin.jar"

# deploy_image REF NAME EXTRA: inspects and creates; the port comes from the image.
deploy_image() {
	req "$JAR" POST /api/images/inspect "$(jq -nc --arg r "$1" '{ref: $r}')"
	expect 200
	jq -c '.report' <<<"$BODY"
	UP=$(jq -r .id <<<"$BODY")
	req "$JAR" POST /api/apps "$(jq -nc --arg up "$UP" --arg n "$2" --argjson extra "$3" \
		'{upload_id: $up, name: $n, memory_mb: 512, ip_access: true, env: []} + $extra')"
	expect 201
	APP_ID=$(jq -r .app.id <<<"$BODY")
	IP_PORT=$(jq -r .app.ip_port <<<"$BODY")
}

# answers URL: any HTTP answer below 500 (a login redirect is fine).
answers() {
	local i code
	for ((i = 0; i < 60; i++)); do
		code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$1" || true)
		if [[ $code =~ ^[234] ]]; then echo "   $1 -> $code"; return 0; fi
		sleep 1
	done
	fail "$1 -> $code"
}

scenario "setup"
out=$("$RUNOVA_BIN" admin create admin)
login "$JAR" admin "$(sed -n 's/^Password: //p' <<<"$out")"
req "$JAR" GET /api/settings
expect 200
req "$JAR" PUT /api/settings "$(jq -c '.runtimes.image = true' <<<"$BODY")"
expect 200
"$RUNOVA_BIN" panel set --images 'ghcr.io/darktama/*,ghcr.io/decolua/*'
pass "runtime image on, allowlist set"

scenario "nineguard as it is"
deploy_image ghcr.io/darktama/nineguard:latest nineguard '{"internal_port": 8080}'
NG_ID=$APP_ID NG_PORT=$IP_PORT
wait_app "$JAR" "$NG_ID"
answers "http://127.0.0.1:$NG_PORT/healthz"
pass "nineguard runs without any setting"

scenario "9router without a start command"
deploy_image ghcr.io/decolua/9router:latest router '{"internal_port": 20128}'
NR_ID=$APP_ID NR_PORT=$IP_PORT
status=""
for ((i = 0; i < 180; i++)); do
	req "$JAR" GET "/api/apps/$NR_ID"
	expect 200
	status=$(jq -r '"\(.app.status) \(.busy)"' <<<"$BODY")
	[[ $status == "failed false" || $status == "running false" ]] && break
	sleep 1
done
jq -c '.latest.problem' <<<"$BODY"
[[ $status == "failed false" ]] || fail "expected a failure, got: $status"
[[ $(jq -r .latest.problem.title <<<"$BODY") == "Entrypoint image butuh root"* ]] || fail "diagnosis: $(jq -c .latest <<<"$BODY")"
pass "fails with the root diagnosis"

scenario "9router with start command and /app/data"
req "$JAR" PATCH "/api/apps/$NR_ID" '{"start_cmd":"node custom-server.js","folders":[{"path":"/app/data"}]}'
expect 200
req "$JAR" POST "/api/apps/$NR_ID/deploy"
expect 202
wait_app "$JAR" "$NR_ID"
answers "http://127.0.0.1:$NR_PORT/"
c=$(container_of admin router)
docker inspect -f 'user={{.Config.User}} readonly={{.HostConfig.ReadonlyRootfs}} capdrop={{.HostConfig.CapDrop}} privileged={{.HostConfig.Privileged}}' "$c"
[[ $(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$c") == true ]] || fail "rootfs is writable"
docker exec "$c" sh -c 'ls -la /app/data && echo kept > /app/data/ci-marker'
pass "9router healthy, rootfs still read-only"

scenario "saved folder survives a redeploy"
req "$JAR" POST "/api/apps/$NR_ID/deploy"
expect 202
sleep 2
wait_app "$JAR" "$NR_ID"
[[ $(docker exec "$(container_of admin router)" cat /app/data/ci-marker) == kept ]] || fail "marker lost"
pass "/app/data kept"

scenario "restart Runova"
"$here/stack.sh" restart-runova
login "$JAR" admin "$(sed -n 's/^Password: //p' <<<"$out")"
wait_app "$JAR" "$NG_ID"
wait_app "$JAR" "$NR_ID"
answers "http://127.0.0.1:$NG_PORT/healthz"
answers "http://127.0.0.1:$NR_PORT/"
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}'
pass "both apps answer after the restart"
