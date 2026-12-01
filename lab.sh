#!/usr/bin/env bash
# Lanzador para Linux (y Git Bash en Windows). Único requisito: Docker.
# Construye la imagen toolbox y ejecuta scripts/lab-inside.sh dentro de ella.
# Uso: ./lab.sh help
set -euo pipefail
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1   # Git Bash: no reescribir rutas tipo /var/run/docker.sock

IMAGE=lab-k8s-toolbox:1

docker build -q -t "$IMAGE" toolbox >/dev/null
# La toolbox se une a la red de kind para hablar con el API server por nombre.
docker network inspect kind >/dev/null 2>&1 || docker network create kind >/dev/null

TTY=(-i); [ -t 0 ] && [ -t 1 ] && TTY=(-it)

exec docker run --rm "${TTY[@]}" --network kind \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v lab-k8s-home:/root \
  -v "$PWD":/lab -w /lab \
  "$IMAGE" bash scripts/lab-inside.sh "$@"
