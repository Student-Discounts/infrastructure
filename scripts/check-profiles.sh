#!/usr/bin/env bash
set -euo pipefail
umask 077
infra=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
workspace=$(dirname "$infra")
chart="$infra/helm/student-discounts"
observability="$infra/helm/observability"
# shellcheck source=../versions.lock
source "$infra/versions.lock"
waf_only=0
case "${1:-}" in
    --waf-only) waf_only=1; shift ;;
esac
[[ $# == 0 ]] || { printf 'Usage: %s [--waf-only]\n' "$0" >&2; exit 1; }
for tool in helm docker yq jq openssl python3 curl; do
    command -v "$tool" >/dev/null || { printf 'Missing %s\n' "$tool" >&2; exit 1; }
done
work=$(mktemp -d "${TMPDIR:-/tmp}/sd-profiles.XXXXXXXX")
work=$(cd "$work" && pwd -P)
network="sd-profile-$(openssl rand -hex 5)"
cleanup() {
    docker rm -f "$network-receiver" "$network-alertmanager" "$network-waf" "$network-gateway" >/dev/null 2>&1 || true
    docker network rm "$network" >/dev/null 2>&1 || true
    rm -rf -- "$work"
}
trap cleanup EXIT

render_gateway() {
    bash "$workspace/gateway/scripts/render-config.sh" --target "$1" --profile "$2" \
        --otlp-endpoint "$3" --origin "$4" --output "$5"
}
render_gateway kubernetes dev '' http://localhost:5173 "$work/kong-off.yml"
render_gateway kubernetes dev http://otel-collector.sd-first.svc:4318 http://localhost:5173 "$work/kong-dev.yml"
render_gateway kubernetes prod http://otel-collector.sd-observability.svc:4318 https://discounts.example.org "$work/kong-prod.yml"
render_gateway compose dev http://otel-collector:4318 http://localhost:5173 "$work/kong-compose.yml"

geo="$workspace/submission/dev/stubs/mappings"
fixture="$infra/deploy/vk-cloud.example.yaml"
yq '{"images": .images, "seniorEmail": .seniorEmail}' "$fixture" > "$work/dev-values.yaml"
chmod 644 "$work"/kong-*.yml
dev_values=(-f "$chart/values-dev.yaml" -f "$work/dev-values.yaml"
    --set-file "geoTimezone=$geo/timezone-moscow.json" --set-file "geoSuggestions=$geo/geo-suggestions.json"
    --set-file "geoNoMatch=$geo/geo-no-match.json")
helm template sd-first "$chart" -n sd-first "${dev_values[@]}" --set-file "kongConfig=$work/kong-off.yml" > "$work/app-off.yml"
helm template sd-first "$chart" -n sd-first "${dev_values[@]}" --set-file "kongConfig=$work/kong-dev.yml" --set telemetry.enabled=true > "$work/app-dev.yml"
helm template sd-prod "$chart" -n sd-prod -f "$chart/values-prod.yaml" -f "$fixture" \
    --set-file "kongConfig=$work/kong-prod.yml" > "$work/app-prod.yml"

map() {
    NAME=$2 KEY=$3 yq -r 'select(.kind == "ConfigMap" and .metadata.name == strenv(NAME)).data[strenv(KEY)]' "$1"
}
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=discounts.example.org' \
    -keyout "$work/tls.key" -out "$work/tls.crt" 2>/dev/null
# Disposable certificate for the unprivileged Nginx container.
chmod 644 "$work/tls.key" "$work/tls.crt"
edge_image=$(docker build -q --target edge --build-arg "WAF_IMAGE=$waf_nginx" \
    -f "$infra/images/web.Dockerfile" "$infra/images")
stage_nginx() {
    local manifest=$1 dir=$2
    mkdir -m 755 "$dir"
    map "$manifest" web-nginx default.conf > "$dir/default.conf"
    map "$manifest" web-nginx modsecurity.conf > "$dir/modsecurity.conf"
    chmod 644 "$dir/"*.conf
    nginx_mounts=(-v "$dir/default.conf:/etc/nginx/conf.d/default.conf:ro"
        -v "$dir/modsecurity.conf:/etc/modsecurity.d/student-discounts.conf:ro"
        -v "$work/tls.key:/etc/nginx/tls/tls.key:ro" -v "$work/tls.crt:/etc/nginx/tls/tls.crt:ro")
}
otel_hosts=(--add-host otel-collector.sd-first.svc:127.0.0.1 --add-host otel-browser.sd-first.svc:127.0.0.1
    --add-host otel-collector.sd-observability.svc:127.0.0.1 --add-host otel-browser.sd-observability.svc:127.0.0.1)
for profile in off dev prod; do
    stage_nginx "$work/app-$profile.yml" "$work/nginx-$profile"
    docker run --rm --add-host gateway:127.0.0.1 "${otel_hosts[@]}" "${nginx_mounts[@]}" "$edge_image" -t
done

docker network create --internal "$network" >/dev/null
# Isolated upstream checks that the edge forwards the whole request body.
docker run -d --name "$network-gateway" --network "$network" --network-alias gateway \
    python:3.13-alpine python -u -c '
from http.server import BaseHTTPRequestHandler, HTTPServer
class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        size = int(self.headers.get("Content-Length", "0"))
        remaining = size
        while remaining:
            chunk = self.rfile.read(min(remaining, 65536))
            if not chunk:
                self.send_error(400)
                return
            remaining -= len(chunk)
        self.send_response(202 if self.path == "/api/v1/media-assets" and size > 10 * 1024**2 else 204)
        self.end_headers()
    do_PATCH = do_PUT = do_DELETE = do_POST
HTTPServer(("0.0.0.0", 8000), Handler).serve_forever()
' >/dev/null
dd if=/dev/zero of="$work/media.bin" bs=1048576 count=10 2>/dev/null
chmod 644 "$work/media.bin"
edge_request() {
    docker exec "$network-waf" curl --silent --show-error --max-time 10 --noproxy '*' --haproxy-protocol \
        --cacert /etc/nginx/tls/tls.crt --connect-to discounts.example.org:443:127.0.0.1:8443 \
        -o /dev/null -w '%{http_code}' "$@"
}
expect_status() {
    local expected=$1 actual
    shift
    actual=$(edge_request "$@")
    [[ "$actual" == "$expected" ]] || { printf 'Expected HTTP %s, got %s\n' "$expected" "$actual" >&2; return 1; }
}
for mode in Off DetectionOnly On; do
    waf_values=(-f "$chart/values-prod.yaml" -f "$fixture")
    if [[ "$mode" != On ]]; then waf_values+=(--set-string "wafMode=$mode"); fi
    helm template sd-prod "$chart" -n sd-prod "${waf_values[@]}" \
        --set-file "kongConfig=$work/kong-prod.yml" --set 'production.loadBalancerSourceCIDRs={127.0.0.1/32}' \
        > "$work/waf-$mode.yml"
    stage_nginx "$work/waf-$mode.yml" "$work/nginx-waf-$mode"
    docker run -d --name "$network-waf" --network "$network" "${otel_hosts[@]}" "${nginx_mounts[@]}" \
        -v "$work/media.bin:/tmp/media.bin:ro" "$edge_image" >/dev/null
    for attempt in {1..20}; do
        if docker exec "$network-waf" curl -fsS --max-time 1 http://127.0.0.1:8082/ready >/dev/null 2>&1; then break; fi
        sleep 0.2
    done
    login=https://discounts.example.org/api/v1/auth/login
    expect_status 204 -H 'Content-Type: application/json' --data '{"email":"student@example.org","password":"sd-test-secret"}' "$login"
    expect_status 204 -X PATCH -H 'Content-Type: application/merge-patch+json' -H 'If-Match: "1"' \
        --data '{"title":"Student discount"}' https://discounts.example.org/api/v1/submissions/draft
    expect_status 204 -X PUT https://discounts.example.org/api/v1/users/student/roles/MODERATOR
    expect_status 204 -X DELETE https://discounts.example.org/api/v1/me/sessions
    # Match browser uploads; CRS intentionally restricts the HTTP Expect header.
    expect_status 202 -H 'Expect:' -F 'file=@/tmp/media.bin;filename=proof.png;type=image/png' \
        https://discounts.example.org/api/v1/media-assets
    docker logs "$network-waf" > "$work/waf-normal.log" 2>&1
    if grep -q -- '-A--$' "$work/waf-normal.log"; then
        printf 'WAF audited a normal login or upload in %s mode\n' "$mode" >&2; exit 1
    fi

    expected=204 json_status=204
    if [[ "$mode" == On ]]; then expected=403 json_status=400; fi
    expect_status "$expected" -H 'Content-Type: application/x-sd-test' \
        -H 'Authorization: Bearer sd-test-secret' --data 'sd-test-secret' "$login?test=sd-test-secret"
    expect_status "$json_status" -H 'Content-Type: application/json' --data '{"email":' "$login"

    # Inert rule probes. The isolated upstream only consumes bytes and cannot
    # execute SQL, render HTML, or open a client-supplied path.
    for probe in 'SQLi:UNION SELECT' 'XSS:<script></script>' 'traversal:../../waf-fixture'; do
        body=$(jq -cn --arg title "${probe#*:}" '$ARGS.named')
        if ! expect_status "$expected" -X PATCH -H 'Content-Type: application/merge-patch+json' \
            -H 'If-Match: "1"' --data "$body" https://discounts.example.org/api/v1/submissions/draft; then
            printf 'WAF %s failed the %s probe\n' "$mode" "${probe%%:*}" >&2; exit 1
        fi
        printf 'PASS: WAF %s %s probe returned HTTP %s\n' "$mode" "${probe%%:*}" "$expected"
    done

    docker stop --time 2 "$network-waf" >/dev/null
    docker logs "$network-waf" > "$work/waf.log" 2>&1
    audit_count=$(awk '/-A--$/ { count++ } END { print count+0 }' "$work/waf.log")
    expected_audits=5
    if [[ "$mode" == Off ]]; then expected_audits=0; fi
    if [[ "$audit_count" != "$expected_audits" ]]; then
        printf 'Expected %s WAF audit records in %s mode, got %s\n' "$expected_audits" "$mode" "$audit_count" >&2
        exit 1
    fi
    if grep -q 'sd-test-secret' "$work/waf.log"; then printf 'WAF logged request data\n' >&2; exit 1; fi
    docker rm "$network-waf" >/dev/null
    printf 'PASS: WAF %s (content policy %s, malformed JSON %s, login, API mutations, 10 MiB upload, audit privacy)\n' \
        "$mode" "$expected" "$json_status"
done
docker rm -f "$network-gateway" >/dev/null
if [[ "$waf_only" == 1 ]]; then exit 0; fi

helm template sd-observability "$observability" -n sd-first -f "$observability/values-dev.yaml" > "$work/obs-dev.yml"
helm template sd-observability "$observability" -n sd-observability -f "$observability/values-prod.yaml" -f "$fixture" \
    --set-string storageClass=csi-ceph-ssd-ru-msk-a-retain > "$work/obs-prod.yml"
if helm template sd-prod "$chart" -f "$chart/values-prod.yaml" > "$work/invalid.log" 2>&1; then
    printf 'Production render accepted missing inputs\n' >&2; exit 1
fi
yq '.production.geoURL = "http://geo-fixture:8080"' "$fixture" > "$work/invalid-values.yml"
if helm template sd-prod "$chart" -n sd-prod -f "$chart/values-prod.yaml" -f "$work/invalid-values.yml" \
    --set-file "kongConfig=$work/kong-prod.yml" > "$work/invalid.log" 2>&1; then
    printf 'Production render accepted fixture Geo\n' >&2; exit 1
fi
bash "$infra/scripts/install-vk-data.sh" --context offline-check --values "$fixture" --render-dir "$work"
python3 "$infra/scripts/validate-profiles.py" "$work" "$observability/files/dashboards"

for profile in off dev prod compose; do
    docker run --rm -e KONG_DATABASE=off --entrypoint kong -v "$work/kong-$profile.yml:/tmp/kong.yml:ro" kong:3.9.4 config parse /tmp/kong.yml >/dev/null
done
KONG_RENDERED_CONFIG="$work/kong-compose.yml" docker compose -f "$workspace/gateway/compose.yaml" \
    -f "$workspace/gateway/compose.observability.yaml" config --quiet
docker compose -f "$infra/compose.observability.yaml" config --quiet

# promtool checks referenced credential files without making a network request.
mkdir "$work/serviceaccount"
printf 'offline-validation\n' > "$work/serviceaccount/token"
cp "$work/tls.crt" "$work/serviceaccount/ca.crt"
chmod 755 "$work/serviceaccount"
chmod 644 "$work/serviceaccount/"*
for profile in dev prod; do
    config="$work/$profile"; mkdir "$config"
    for spec in 'otel-collector collector.yaml' 'prometheus prometheus.yml' 'prometheus scrape-kubernetes.yml' \
                'prometheus alerts.yml' 'loki loki.yaml' 'tempo tempo.yaml'; do
        read -r name key <<< "$spec"
        map "$work/obs-$profile.yml" "$name" "$key" > "$config/$key"
    done
    if [[ "$profile" == prod ]]; then
        map "$work/obs-$profile.yml" prometheus alertmanager-targets.json > "$config/alertmanager-targets.json"
    fi
    chmod 755 "$config"
    chmod 644 "$config"/*
    docker run --rm -e SD_OBSERVABILITY_PROFILE="$profile" -v "$config:/etc/sd:ro" "$collector" validate --config=/etc/sd/collector.yaml
    docker run --rm --entrypoint /bin/promtool -v "$config:/etc/sd:ro" \
        -v "$work/serviceaccount:/var/run/secrets/kubernetes.io/serviceaccount:ro" \
        "$prometheus" check config /etc/sd/prometheus.yml
    docker run --rm -e AWS_ACCESS_KEY_ID=test -e AWS_SECRET_ACCESS_KEY=test -v "$config:/etc/sd:ro" "$loki" \
        -config.file=/etc/sd/loki.yaml -config.expand-env=true -verify-config=true
    docker run --rm -e AWS_ACCESS_KEY_ID=test -e AWS_SECRET_ACCESS_KEY=test -v "$config:/etc/sd:ro" "$tempo" \
        -config.file=/etc/sd/tempo.yaml -config.expand-env=true -config.verify=true
done
docker run --rm --entrypoint /bin/promtool -v "$observability/files/rules:/rules:ro" "$prometheus" test rules /rules/alerts.test.yml

# Use the production notification configuration and mount its webhook URL from
# a file. Shorten timings only for this isolated firing/recovery transport check.
map "$work/obs-prod.yml" alertmanager alertmanager.yml > "$work/alertmanager.yml"
chmod 644 "$work/alertmanager.yml"
docker run --rm --entrypoint /bin/amtool -v "$work/alertmanager.yml:/etc/alertmanager/alertmanager.yml:ro" \
    "$alertmanager" check-config /etc/alertmanager/alertmanager.yml
mkdir "$work/webhook"; chmod 755 "$work/webhook"
printf 'http://receiver:8080/notification\n' > "$work/webhook/webhook-url"
chmod 644 "$work/webhook/webhook-url"
yq -i '.route.group_wait = "1s" | .route.group_interval = "1s"' "$work/alertmanager.yml"
docker run -d --name "$network-receiver" --network "$network" --network-alias receiver python:3.13-alpine python -u -c '
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/notification" and any(a["labels"]["alertname"] == "SdNotificationSmoke" for a in data["alerts"]):
            print("verified " + data["status"], flush=True)
        self.send_response(204)
        self.end_headers()
HTTPServer(("0.0.0.0",8080), Handler).serve_forever()
' >/dev/null
chmod 644 "$work/alertmanager.yml"
docker run -d --name "$network-alertmanager" --network "$network" --network-alias alertmanager \
    -v "$work/alertmanager.yml:/etc/alertmanager/alertmanager.yml:ro" -v "$work/webhook:/run/sd-secrets:ro" \
    "$alertmanager" --config.file=/etc/alertmanager/alertmanager.yml --cluster.listen-address= >/dev/null
wait_signal() {
    local deadline=$((SECONDS+22))
    until "$@"; do (( SECONDS < deadline )) || return 1; sleep 1; done
}
wait_signal docker exec "$network-receiver" python -c \
    'from urllib.request import urlopen; urlopen("http://alertmanager:9093/-/ready", timeout=2).close()' >/dev/null 2>&1
alert() {
    docker exec "$network-receiver" python -c '
import datetime, json, sys
from urllib.request import Request, urlopen
now = datetime.datetime.now(datetime.timezone.utc)
payload = [{"labels":{"alertname":"SdNotificationSmoke"}, "startsAt":(now-datetime.timedelta(minutes=1)).isoformat(),
            "endsAt":(now+datetime.timedelta(seconds=int(sys.argv[1]))).isoformat()}]
request = Request("http://alertmanager:9093/api/v2/alerts", data=json.dumps(payload).encode(),
                  headers={"Content-Type": "application/json"})
urlopen(request, timeout=3).close()' "$1"
}
received() { docker logs "$network-receiver" 2>&1 | grep -Fxq "verified $1"; }
alert 120
wait_signal received firing
alert -1
wait_signal received resolved
printf 'PASS: profiles, pinned native configuration validators, Prometheus rules and actual Alertmanager firing/resolution delivery\n'
