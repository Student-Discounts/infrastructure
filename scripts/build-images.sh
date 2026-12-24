#!/usr/bin/env bash
set -euo pipefail
umask 077
fail() { printf '%s\n' "$*" >&2; exit 1; }
infra=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
workspace=$(dirname "$infra")
# shellcheck source=../versions.lock
source "$infra/versions.lock"
profile= registry= output= publish=0
while (( $# )); do
    case $1 in
        --minikube) profile=${2:?}; shift 2 ;;
        --registry) registry=${2:?}; shift 2 ;;
        --output) output=${2:?}; shift 2 ;;
        --publish) publish=1; shift ;;
        *) fail "Unknown argument: $1" ;;
    esac
done
[[ -n "$output" ]] || fail 'Pass --output FILE'
if [[ -n "$profile" ]]; then
    [[ -z "$registry" && "$publish" == 0 ]] || fail 'Minikube builds never publish images'
else
    [[ -n "$registry" && "$publish" == 1 ]] || fail 'Registry builds require --registry HOST/PATH and explicit --publish'
    [[ "$registry" =~ ^[a-z0-9][a-z0-9.:/-]+[a-z0-9]$ && "$registry" == */* ]] || fail 'Expected a registry host and repository prefix'
fi

moderation=${MODERATION_SOURCE:-"$workspace/moderation"}
web=${WEB_SOURCE:-"$workspace/web"}
[[ "$moderation" == /* && "$web" == /* ]] || fail 'MODERATION_SOURCE and WEB_SOURCE must be absolute paths'
work=$(mktemp -d "${TMPDIR:-/tmp}/sd-build.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
run_tag="$(date -u +%Y%m%d%H%M%S)-$(openssl rand -hex 4)"
mkdir "$work/spring" "$work/web"
spring_target=runtime
if [[ ${SD_OBSERVABILITY:-0} == 1 || "$publish" == 1 ]]; then
    spring_target=instrumented
    bash "$infra/scripts/fetch-java-agent.sh" "$work/spring/opentelemetry-javaagent.jar"
fi
printf 'images:\n' > "$work/images.yaml"

record() { printf '  %s: "%s"\n' "$1" "$2" >> "$work/images.yaml"; }
load_image() {
    if ! docker exec "$profile" docker image inspect "$1" >/dev/null 2>&1; then
        docker save "$1" | docker exec -i "$profile" docker load
    fi
}
build_image() {
    local app=$1 recipe=$2 context=$3
    shift 3
    if [[ -n "$profile" ]]; then
        local image="sd-$app:$run_tag"
        docker build -f "$recipe" -t "$image" "$@" "$context"
        load_image "$image"
        record "$app" "$image"
    else
        local repository="$registry/$app" metadata="$work/$app.json"
        docker buildx build --platform linux/amd64 --push --metadata-file "$metadata" \
            -f "$recipe" -t "$repository:$run_tag" "$@" "$context"
        record "$app" "$repository@$(jq -er '."containerimage.digest" | select(test("^sha256:[a-f0-9]{64}$"))' "$metadata")"
    fi
}
build_spring_image() {
    [[ -f "$2" ]] || fail "Build did not produce $2"
    cp "$2" "$work/spring/app.jar"
    build_image "$1" "$infra/images/spring.Dockerfile" "$work/spring" --target "$spring_target"
}

(cd "$workspace/auth" && mvn --batch-mode -DskipTests package)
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
(cd "$workspace/antifraud" && gradle bootJar)
build_spring_image antifraud "$workspace/antifraud/build/libs/antifraud-service.jar"

cp "$web/"{package.json,package-lock.json,index.html,tsconfig.json,vite.config.ts} "$work/web/"
cp -R "$web/src" "$work/web/"
mkdir -p "$work/web/public"
[[ ! -d "$web/public" ]] || cp -R "$web/public/." "$work/web/public/"
cp "$infra/images/"{nginx.conf,nginx-main.conf} "$work/web/"
build_image web "$infra/images/web.Dockerfile" "$work/web" --build-arg "WAF_IMAGE=$waf_nginx"
if [[ -n "$profile" ]]; then
    docker image inspect kong:3.9.4 >/dev/null 2>&1 || docker pull kong:3.9.4
    load_image kong:3.9.4
    record gateway kong:3.9.4
else
    mkdir "$work/gateway"
    printf 'FROM kong:3.9.4\n' > "$work/gateway/Dockerfile"
    build_image gateway "$work/gateway/Dockerfile" "$work/gateway"
fi
mv -- "$work/images.yaml" "$output"
