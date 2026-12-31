#!/usr/bin/env bash
# Installs the Ansible collections for the deploy, infra and ci workflows, retrying because
# galaxy.ansible.com sometimes answers 503 for a while (2026-12-28: it failed a weekly deploy).
# Any failure is retried: a real one (a missing version) only costs the waits below.
#
#   galaxy-install.sh [requirements-file]   (default requirements.yml, relative to the cwd)
#
# Up to 4 attempts, 15, 30 and 60 s apart. Exits 0, or with the last ansible-galaxy exit code.
# Needs ansible-galaxy on PATH.

set -euo pipefail

requirements="${1:-requirements.yml}"
delays=(15 30 60)
attempts=$((${#delays[@]} + 1))

for ((attempt = 1; ; attempt++)); do
  code=0
  ansible-galaxy collection install -r "$requirements" || code=$?
  [ "$code" -ne 0 ] || exit 0
  if [ "$attempt" -ge "$attempts" ]; then
    echo "::error::ansible-galaxy failed ${attempts} times (last exit code ${code})."
    exit "$code"
  fi
  delay="${delays[attempt - 1]}"
  echo "::warning::ansible-galaxy failed (exit code ${code}, attempt ${attempt} of ${attempts}); retrying in ${delay} s."
  sleep "$delay"
done
