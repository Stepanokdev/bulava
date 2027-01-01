#!/bin/bash
# server/docker.ts against a real daemon: a throwaway one in a container, which nothing else uses. Needs Docker here.
set -euo pipefail
cd "$(dirname "$0")/.."
N="bulava-clean-$$"; T="$(mktemp -d)"
trap 'docker rm -fv "$N" >/dev/null 2>&1 || true; docker volume rm "$N" >/dev/null 2>&1 || true; rm -r "$T"' EXIT
cat > "$T/check.ts" <<TS
import { cleanDocker, dockerUse } from "$PWD/server/docker.ts";
const counts = async () => { const u = (await dockerUse())!; return [u.running, u.kinds.containers.count, u.kinds.images.count, u.kinds.volumes.count, u.kinds.cache.count > 0].join(); };
const is = (what: string, got: string, want: string) => { console.log(got === want ? "PASS" : "FAIL", what, got); if (got !== want) process.exitCode = 1; };
is("before: running, containers, images, volumes, cache", await counts(), "1,2,2,2,true");
is("unused: no error", await cleanDocker("unused"), "");
is("unused keeps what runs and every volume", await counts(), "1,1,1,2,false");
is("all: no error", await cleanDocker("all"), "");
is("all leaves nothing", await counts(), "0,0,0,0,false");
is("all on an empty Docker: no error", await cleanDocker("all"), "");
TS
node_modules/.bin/esbuild "$T/check.ts" --bundle --platform=node --format=esm --outfile="$T/check.mjs" --log-level=error
docker run -d --privileged --name "$N" -v "$N:/run/user/999" -e DOCKER_TLS_CERTDIR= docker:dind dockerd -H unix:///run/user/999/docker.sock >/dev/null
in_it() { docker exec -e DOCKER_HOST=unix:///run/user/999/docker.sock "$N" "$@"; }
for _ in $(seq 60); do in_it docker info >/dev/null 2>&1 && break; sleep 0.5; done
in_it sh -ec 'docker run -d -v used:/d alpine sleep 600; docker create -v kept:/d alpine true; printf "FROM alpine\nRUN echo 1 > /x\n" | docker build -q -t made -' >/dev/null 2>&1
docker run --rm -v "$N:/run/user/999" -v "$T:/t:ro" -e DOCKER_HOST=unix:///run/user/999/docker.sock node:22-alpine sh -c 'apk add -q docker-cli >/dev/null && node /t/check.mjs'
