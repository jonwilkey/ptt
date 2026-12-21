#!/usr/bin/env bash
# Adds mirror.gcr.io as a Docker Hub registry mirror in /etc/docker/daemon.json (keeping the
# other keys) and restarts dockerd. Used by the docker-hub-mirror and setup-buildx actions; see
# docker-hub-mirror/action.yml for why.
set -euo pipefail
current=/etc/docker/daemon.json
[ -s "$current" ] || echo '{}' | sudo tee "$current" > /dev/null
jq '. * {"registry-mirrors": ["https://mirror.gcr.io"]}' "$current" > "$RUNNER_TEMP/daemon.json"
sudo install -m 0644 "$RUNNER_TEMP/daemon.json" "$current"
cat "$current"
# Clears systemd's start counter: jobs that restart Docker twice within seconds otherwise fail
# at random with "start of the service was attempted too often".
sudo systemctl reset-failed docker.service
sudo systemctl restart docker
for _ in $(seq 30); do
  if docker info > /dev/null 2>&1; then break; fi
  sleep 1
done
docker info --format 'Docker {{.ServerVersion}}, mirrors {{.RegistryConfig.Mirrors}}'
