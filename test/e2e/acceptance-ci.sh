#!/usr/bin/env bash
# Temporary: nine public images as separate apps, dummy settings only. Needs `stack.sh up`.
# Reports every app instead of stopping at the first failure.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$here/env.sh"
PANEL="https://127.0.0.1:$PANEL_PORT"; WORK="$(mktemp -d)"
source "$here/lib.sh"
JAR="$WORK/admin.jar"
out=$("$RUNOVA_BIN" admin create admin)
login "$JAR" admin "$(sed -n 's/^Password: //p' <<<"$out")"
req "$JAR" GET /api/me; me=$(jq -r .id <<<"$BODY")
req "$JAR" PATCH "/api/users/$me" '{"quota":{"apps":12,"memory_mb":4096,"disk_mb":12288}}'; expect 200
req "$JAR" GET /api/settings
req "$JAR" PUT /api/settings "$(jq -c '.runtimes.image = true' <<<"$BODY")"; expect 200
"$RUNOVA_BIN" panel set --images 'ghcr.io/darktama/*,ghcr.io/decolua/*,ghcr.io/faridahmad013/zgate'

declare -A IDS PORTS
bad=0
# app NAME REF PORT MEM DISK EXTRA_JSON; ENV is NAME=VALUE lines on stdin
app() {
	local name=$1 ref=$2 port=$3 mem=$4 disk=$5 extra=$6 env id ip i st code
	env=$(jq -Rnc '[inputs | select(length>0) | capture("^(?<name>[^=]+)=(?<value>.*)$") | . + {secret:false}]')
	echo "== $name"
	req "$JAR" POST /api/images/inspect "$(jq -nc --arg r "$ref" '{ref:$r}')"
	[[ $CODE == 200 ]] || { echo "   RESULT $name INSPECT $CODE $BODY"; bad=1; return; }
	local folders; folders=$(jq -c '[.report.folders[] | {path}]' <<<"$BODY")
	echo "   warnings: $(jq -c .report.warnings <<<"$BODY") folders: $folders"
	req "$JAR" POST /api/apps "$(jq -nc --arg up "$(jq -r .id <<<"$BODY")" --arg n "$name" --argjson p "$port" --argjson m "$mem" --argjson d "$disk" --argjson e "$env" --argjson f "$folders" --argjson x "$extra" \
		'{upload_id:$up,name:$n,internal_port:$p,memory_mb:$m,disk_mb:$d,ip_access:true,env:$e,folders:$f} + $x')"
	[[ $CODE == 201 ]] || { echo "   RESULT $name CREATE $CODE $BODY"; bad=1; return; }
	id=$(jq -r .app.id <<<"$BODY"); ip=$(jq -r .app.ip_port <<<"$BODY"); IDS[$name]=$id; PORTS[$name]=$ip
	for ((i = 0; i < 150; i++)); do
		req "$JAR" GET "/api/apps/$id"; st=$(jq -r '"\(.app.status) \(.busy)"' <<<"$BODY")
		[[ $st == "running false" || $st == "failed false" ]] && break; sleep 1
	done
	if [[ $st != "running false" ]]; then
		echo "   RESULT $name FAILED ($st) $(jq -c '.latest.problem' <<<"$BODY")"
		jq -r '.latest.failure_log // ""' <<<"$BODY" | tail -15 | cut -c1-300 | sed 's/^/   | /'; bad=1; return
	fi
	code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:$ip/")
	echo "   RESULT $name RUNNING http=$code"
}
app nineguard ghcr.io/darktama/nineguard:latest 8080 256 5120 '{}' </dev/null
app router ghcr.io/decolua/9router:latest 20128 512 512 '{"start_cmd":"node custom-server.js","folders":[{"path":"/app/data"}]}' </dev/null
app promptpaste ghcr.io/darktama/promptpaste:latest 8787 128 256 '{}' </dev/null
app parental ghcr.io/darktama/parentalcontrol-server:feat-r7-dashboard-chat 8080 128 256 '{}' <<<$'PCS_DOMAIN=pc.example.test\nPCS_ORIGIN=https://pc.example.test\nPCS_TZ=Asia/Jakarta'
app crashpulse ghcr.io/darktama/crashpulse:latest 8085 128 256 '{}' <<<$'GITHUB_CLIENT_ID=dummy\nGITHUB_CLIENT_SECRET=dummy\nGITHUB_ALLOWED_REPO=example/example\nSESSION_SECRET=dummy-dummy-dummy-dummy-dummy-dummy\nPROJECT_KEYS=demo:dummy\nGITHUB_PERMISSION_TOKEN=dummy'
app socketfery ghcr.io/darktama/socketfery:latest 8080 128 256 '{}' <<<$'TICKET_SECRET=dummy-dummy-dummy-dummy-dummy-dummy\nALLOWED_ORIGINS=https://arcade.example.test'
app greeddiver ghcr.io/darktama/greeddiver-api:latest 8080 128 256 '{}' </dev/null
app zgate ghcr.io/faridahmad013/zgate:latest 20131 128 256 '{}' <<<$'GATEWAY_ADMIN_KEY=dummy-dummy-dummy-dummy-dummy-dummy\nZCODE_BRIDGE_TOKEN=dummy-dummy-dummy-dummy'
app bili ghcr.io/darktama/billion-context:latest 8787 256 256 '{}' <<<$'XDG_CONFIG_HOME=/data/config\nXDG_DATA_HOME=/data/share\nXDG_CACHE_HOME=/data/cache\nXDG_STATE_HOME=/data/state'

echo "== files each app wrote"
for n in "${!IDS[@]}"; do
	c=$(docker ps --filter "label=runova.app=${IDS[$n]}" --format '{{.Names}}' | head -1); [[ -n $c ]] || continue
	d=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}' "$c")
	echo "-- $n uid=$(docker inspect -f '{{.Config.User}}' "$c") anonvol=$(docker inspect -f '{{range .Mounts}}{{if eq .Type "volume"}}{{.Destination}} {{end}}{{end}}' "$c")"
	sudo find "$d" -type f -printf '%U %s %P\n' | head -8 | sed 's/^/   /'
	[[ $n == bili ]] && docker exec "$c" sh -c 'find /tmp -type f | head -5' | sed 's/^/   tmp: /'
done
echo "== redeploy all, data must stay"
for n in "${!IDS[@]}"; do
	c=$(docker ps --filter "label=runova.app=${IDS[$n]}" --format '{{.Names}}' | head -1); [[ -n $c ]] || continue
	d=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}' "$c")
	b=$(sudo find "$d" -type f -name '*.db' -printf '%i %P\n' | sort | md5sum)
	req "$JAR" POST "/api/apps/${IDS[$n]}/deploy"; sleep 2
	for ((i = 0; i < 90; i++)); do req "$JAR" GET "/api/apps/${IDS[$n]}"; [[ $(jq -r .busy <<<"$BODY") == false ]] && break; sleep 1; done
	a=$(sudo find "$d" -type f -name '*.db' -printf '%i %P\n' | sort | md5sum)
	echo "   $n: $(jq -r '"\(.app.status) latest=\(.latest.status)"' <<<"$BODY") db files $([[ $a == "$b" ]] && echo same || echo CHANGED)"
done
sleep 10
echo "== memory"
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}'
echo "runova rss kB: $(ps -o rss= -p "$(cat "$STATE/runova.pid")")"
rm -rf "$WORK"; exit $bad
