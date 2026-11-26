#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077

fail() { printf '%s\n' "$*" >&2; exit 1; }

: "${SD_E2E_SENIOR_EMAIL:?Set SD_E2E_SENIOR_EMAIL to the local senior moderator email}"
unset SD_E2E_SENIOR_PASSWORD
if [[ -n "${JAVA_HOME:-}" ]]; then
    [[ -x "$JAVA_HOME/bin/javac" && -x "$JAVA_HOME/bin/java" ]] || fail 'JAVA_HOME must point to a JDK.'
    export PATH="$JAVA_HOME/bin:$PATH"
fi
for tool in docker helm kubectl minikube java javac gradle mvn python3 curl jq openssl git; do
    command -v "$tool" >/dev/null || fail "Required command not found: $tool"
done
java_major=$(java -XshowSettings:properties -version 2>&1 | awk '$1 == "java.specification.version" { print $3 }')
[[ "$java_major" == 25 ]] || fail "Java 25 is required (found ${java_major:-unknown}); set JAVA_HOME or PATH."
docker info >/dev/null

infra=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
workspace=$(dirname "$infra")
chart="$infra/helm/student-discounts"
profile=sd-first
namespace=sd-first
release=sd-first
kube=(kubectl --context "$profile" -n "$namespace")
registry_port=18085

work=$(mktemp -d "${TMPDIR:-/tmp}/sd-first.XXXXXXXX")
moderation_worktree=
registry_pid=

stop_registry_forward() {
    if [[ -n "$registry_pid" ]]; then
        kill "$registry_pid" 2>/dev/null || true
        wait "$registry_pid" 2>/dev/null || true
        registry_pid=
    fi
}

cleanup() {
    local status=$?
    stop_registry_forward
    if [[ -n "$moderation_worktree" && -d "$moderation_worktree" ]]; then
        if ! git -C "$workspace/moderation" worktree remove --force "$moderation_worktree"; then
            printf 'Could not remove the temporary worktree at %s; leaving it intact.\n' "$moderation_worktree" >&2
            if [[ "$status" == 0 ]]; then status=1; fi
            exit "$status"
        fi
    fi
    rm -rf -- "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Keep route, plugin and CORS configuration intact; only replace the six known upstreams.
awk '
    BEGIN {
        service[8080] = "auth"; service[8081] = "submission"; service[8082] = "moderation"
        service[8083] = "media"; service[8084] = "catalog"; service[8085] = "search"
    }
    /^  - name: / { name = $3 }
    /^    url: http:\/\/host[.]docker[.]internal:808[0-5][[:space:]]*$/ {
        port = substr($2, length($2) - 3)
        if (name == service[port]) {
            sub(/http:\/\/host[.]docker[.]internal:/, "http://" name ":")
            ++count[port]
        }
    }
    !/^[[:space:]]*#/ && /host[.]docker[.]internal/ {
        printf "Unresolved Kong upstream on line %d\n", NR > "/dev/stderr"
        failed = 1
    }
    { print }
    END {
        for (port in service) {
            if (count[port] != 1) {
                printf "Expected one Kong upstream for %s:%s\n", service[port], port > "/dev/stderr"
                failed = 1
            }
        }
        exit failed
    }
' "$workspace/gateway/kong.yml" > "$work/kong.yml"

has_moderation_sources() {
    [[ -f "$1/build.gradle" && -f "$1/moderation-service/build.gradle" && -f "$1/media-service/build.gradle" ]]
}
moderation=${MODERATION_SOURCE:-"$workspace/moderation"}
if ! has_moderation_sources "$moderation"; then
    [[ -z "${MODERATION_SOURCE:-}" ]] || fail "MODERATION_SOURCE does not contain both Gradle services: $moderation"
    moderation_worktree="$work/moderation"
    git -C "$workspace/moderation" worktree add --detach "$moderation_worktree" origin/dev
    moderation=$moderation_worktree
    has_moderation_sources "$moderation" || fail 'moderation origin/dev does not contain both Gradle services.'
fi

minikube start -p "$profile" --keep-context --driver=docker --cpus=8 --memory=8192
# Minikube and the host Docker builder share Docker Desktop's disk image.
free_kib=$(minikube -p "$profile" ssh -- df -Pk /var/lib/docker | awk 'END { print $4 }')
[[ "$free_kib" =~ ^[0-9]+$ ]] || fail 'Could not determine Minikube Docker disk space.'
((free_kib >= 5 * 1024 * 1024)) || fail \
    "Minikube Docker storage has $((free_kib / 1024)) MiB free; allow at least 5 GiB before loading images."
if [[ -z $("${kube[@]}" get namespace "$namespace" --ignore-not-found -o name) ]]; then
    "${kube[@]}" create namespace "$namespace"
fi

generate_credentials() {
    local dir=$1 key value
    shift
    for key; do
        value=$(openssl rand -hex 24)
        printf '%s' "$value" > "$dir/$key"
    done
}

generate_jwt() {
    local dir=$1
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$dir/private.pem"
    openssl pkey -in "$dir/private.pem" -pubout -out "$dir/public.pem"
}

ensure_secret() {
    local name=$1 generator=$2 current missing key
    local -a files=()
    shift 2
    current=$("${kube[@]}" get secret "$name" --ignore-not-found -o json)
    if [[ -n "$current" ]]; then
        missing=$(jq -r --args '.data as $data | $ARGS.positional[] | select(($data[.] // "") == "")' "$@" <<< "$current")
        [[ -z "$missing" ]] || fail "Secret $namespace/$name has missing or empty keys: $missing"
        return
    fi

    local dir="$work/$name"
    mkdir "$dir"
    "$generator" "$dir" "$@"
    for key; do files+=(--from-file "$key=$dir/$key"); done
    "${kube[@]}" create secret generic "$name" "${files[@]}"
    rm -rf -- "$dir"
}

ensure_secret sd-first-secrets generate_credentials \
    auth-db-password submission-db-password moderation-db-password media-db-password \
    catalog-db-password search-db-password s3-user s3-password media-token
ensure_secret sd-first-jwt generate_jwt private.pem public.pem

run_tag="$(date -u +%Y%m%d%H%M%S)-$(openssl rand -hex 4)"

build_image() {
    local app=$1 recipe=$2 context=$3 image
    image="sd-$app:$run_tag"
    docker build -f "$recipe" -t "$image" "$context"
    docker save "$image" | docker exec -i "$profile" docker load
}

build_spring_image() {
    local app=$1 jar=$2
    [[ -f "$jar" ]] || fail "Build did not produce $jar"
    cp "$jar" "$work/spring/app.jar"
    build_image "$app" "$infra/images/spring.Dockerfile" "$work/spring"
}

mkdir "$work/spring" "$work/web"
(cd "$workspace/auth" && mvn -DskipTests package)
build_spring_image auth "$workspace/auth/target/sd-auth-0.0.1-SNAPSHOT.jar"
(cd "$workspace/submission" && gradle bootJar)
build_spring_image submission "$workspace/submission/build/libs/submission-service.jar"
(cd "$moderation" && gradle :moderation-service:bootJar :media-service:bootJar)
build_spring_image moderation "$moderation/moderation-service/build/libs/moderation-service.jar"
build_spring_image media "$moderation/media-service/build/libs/media-service.jar"
(cd "$workspace/catalog" && gradle bootJar)
build_spring_image catalog "$workspace/catalog/build/libs/catalog-service.jar"
(cd "$workspace/search" && gradle bootJar)
build_spring_image search "$workspace/search/build/libs/search-service-0.0.1-SNAPSHOT.jar"

cp "$workspace/web/"{package.json,package-lock.json,index.html,tsconfig.json,vite.config.ts} "$work/web/"
cp -R "$workspace/web/src" "$work/web/"
cp "$infra/images/nginx.conf" "$work/web/"
build_image web "$infra/images/web.Dockerfile" "$work/web"

geo="$workspace/submission/dev/stubs/mappings"
printf '%s' "$SD_E2E_SENIOR_EMAIL" > "$work/senior-email"
values=(
    --set-string "imageTag=$run_tag"
    --set-file "seniorEmail=$work/senior-email"
    --set-file "kongConfig=$work/kong.yml"
    --set-file "geoTimezone=$geo/timezone-moscow.json"
    --set-file "geoSuggestions=$geo/geo-suggestions.json"
    --set-file "geoNoMatch=$geo/geo-no-match.json"
)
helm lint "$chart" "${values[@]}"
# Pull dependencies through the host Docker daemon. The Minikube node may not
# have Docker Desktop's proxy settings or cached registry layers.
dependency_images=$(helm template "$release" "$chart" -n "$namespace" "${values[@]}" |
    awk '$1 == "image:" { gsub(/"/, "", $2); if ($2 !~ /^sd-/) print $2 }' |
    sort -u)
while IFS= read -r image; do
    if docker exec "$profile" docker image inspect "$image" >/dev/null 2>&1; then
        continue
    fi
    if ! docker image inspect "$image" >/dev/null 2>&1; then
        docker pull "$image"
    fi
    docker save "$image" | docker exec -i "$profile" docker load
done <<< "$dependency_images"
helm upgrade --install "$release" "$chart" "${values[@]}" \
    --kube-context "$profile" -n "$namespace" --create-namespace --wait --wait-for-jobs --timeout 12m

registry="http://127.0.0.1:$registry_port"
forward_log="$work/schema-registry-port-forward.log"
"${kube[@]}" port-forward --address 127.0.0.1 svc/schema-registry "$registry_port:8081" > "$forward_log" 2>&1 &
registry_pid=$!
deadline=$((SECONDS + 30))
while :; do
    if ! kill -0 "$registry_pid" 2>/dev/null || ((SECONDS >= deadline)); then
        cat "$forward_log" >&2
        fail "Could not reach Schema Registry through localhost:$registry_port."
    fi
    if grep -Fq "Forwarding from 127.0.0.1:$registry_port ->" "$forward_log" &&
        curl --fail --silent --connect-timeout 1 --max-time 2 "$registry/subjects" >/dev/null; then
        break
    fi
    sleep 1
done
CATALOG_SCHEMA_REGISTRY_URL="$registry" bash "$workspace/catalog/scripts/register-search-schema.sh"
printf '\n'
stop_registry_forward

"${kube[@]}" exec deploy/catalog-db -- psql -U catalog -d catalog -v ON_ERROR_STOP=1 \
    -c "INSERT INTO categories(code,name) VALUES ('cafe','Кафе') ON CONFLICT (code) DO NOTHING"

printf 'Ready: Helm release %s in context %s, namespace %s. See README.md for port-forwards and the API smoke.\n' \
    "$release" "$profile" "$namespace"
