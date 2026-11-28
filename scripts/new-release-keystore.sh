#!/usr/bin/env bash
# Generate the Android release signing key and store it in infra/secrets/github.sops.yaml
# (ADR 0015; docs/runbooks/github-setup.md section 2a): ANDROID_KEYSTORE_BASE64,
# ANDROID_KEYSTORE_PASSWORD, ANDROID_KEY_ALIAS (ptt) and ANDROID_SIGNING_CERT_SHA256 (colon
# format, as the android-release workflow normalizes it). ANDROID_KEY_PASSWORD stays empty: a
# PKCS12 keystore has one password and the build falls back to the store password.
# Refuses when ANDROID_KEYSTORE_BASE64 is already set, and has no --force: replacing the release
# key breaks updates for every installed phone. The password travels only in environment
# variables and stdin pipes, the key files only in a mktemp dir that is removed on exit.
# Prints the PUBLIC SHA-1 and SHA-256 fingerprints (the Firebase API key restriction needs them).
# Usage: scripts/new-release-keystore.sh
# Needs sops (admin age key), keytool (JDK), base64 and python3.
# Env overrides, for tests: PTT_REPO_ROOT, PTT_SOPS_FILE.
# Exit codes: 0 done, 1 refused or failed, 2 bad usage.

set -euo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=${PTT_REPO_ROOT:-$(cd -- "$here/.." && pwd -P)}
sops_file=${PTT_SOPS_FILE:-$root/infra/secrets/github.sops.yaml}

[ $# -eq 0 ] || { echo "usage: $0 (takes no arguments; there is deliberately no --force)" >&2; exit 2; }

for tool in sops keytool base64 python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool" >&2; exit 1; }
done

# The decrypted JSON lives only in this pipe. The helper prints the state of the keystore field.
state=$(sops -d --output-type json "$sops_file" | python3 -I -c '
import json, sys
d = json.load(sys.stdin)
if "ANDROID_KEYSTORE_BASE64" not in d:
    print("absent")
else:
    v = d["ANDROID_KEYSTORE_BASE64"]
    print("empty" if v is None or str(v).strip() == "" else "set")
')
case "$state" in
  empty) ;;
  set)
    {
      echo "ANDROID_KEYSTORE_BASE64 is already set in ${sops_file#"$root"/}: refusing to continue."
      echo "Replacing the release key breaks updates for every phone that has the app installed"
      echo "(Android rejects an update signed with a different key). There is no --force; if you"
      echo "really must start over, clear the field by hand with sops first."
    } >&2
    exit 1
    ;;
  *) echo "ANDROID_KEYSTORE_BASE64 is not a field of ${sops_file#"$root"/}" >&2; exit 1 ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# 32 alphanumeric characters. `|| true`: tr gets SIGPIPE when head has its 32 bytes.
pw=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 32 || true)
[ "${#pw}" -eq 32 ] || { echo "could not read random bytes" >&2; exit 1; }
export PTT_KS_PASSWORD=$pw

ks=$work/ptt-release.jks
keytool -genkeypair -keystore "$ks" -alias ptt -keyalg RSA -keysize 4096 -validity 10000 \
  -dname "CN=Family PTT" -storepass:env PTT_KS_PASSWORD -keypass:env PTT_KS_PASSWORD >/dev/null 2>&1 ||
  { echo "keytool -genkeypair failed" >&2; exit 1; }

listing=$(keytool -list -v -alias ptt -keystore "$ks" -storepass:env PTT_KS_PASSWORD 2>/dev/null) ||
  { echo "keytool -list failed" >&2; exit 1; }
sha1=$(printf '%s\n' "$listing" | sed -n 's/^[[:space:]]*SHA1:[[:space:]]*//p' | head -n1)
sha256=$(printf '%s\n' "$listing" | sed -n 's/^[[:space:]]*SHA256:[[:space:]]*//p' | head -n1)
printf '%s\n' "$sha256" | grep -Eq '^([0-9A-F]{2}:){31}[0-9A-F]{2}$' ||
  { echo "could not read the SHA-256 fingerprint from keytool" >&2; exit 1; }
printf '%s\n' "$sha1" | grep -Eq '^([0-9A-F]{2}:){19}[0-9A-F]{2}$' ||
  { echo "could not read the SHA-1 fingerprint from keytool" >&2; exit 1; }

# Every value is base64, alphanumeric or colon-separated hex, so wrapping in quotes is valid JSON.
put() {
  printf '"%s"' "$2" | sops set --value-stdin "$sops_file" "[\"$1\"]" ||
    { echo "sops set $1 failed" >&2; exit 1; }
}
# BASE64 goes last: the refusal guard above looks only at it, so "set" must mean the whole set is
# stored. If an earlier write fails the keystore is not stored and a rerun is allowed.
put ANDROID_KEYSTORE_PASSWORD "$pw"
put ANDROID_KEY_ALIAS ptt
put ANDROID_SIGNING_CERT_SHA256 "$sha256"
put ANDROID_KEYSTORE_BASE64 "$(base64 -w0 "$ks")"

echo "Release keystore generated; ANDROID_KEYSTORE_BASE64, ANDROID_KEYSTORE_PASSWORD,"
echo "ANDROID_KEY_ALIAS and ANDROID_SIGNING_CERT_SHA256 are now in ${sops_file#"$root"/}"
echo "(ANDROID_KEY_PASSWORD stays empty; the build uses the store password)."
echo
echo "Public certificate fingerprints (for the Firebase API key restriction):"
echo "SHA-1:   $sha1"
echo "SHA-256: $sha256"
echo
echo "The keystore exists now only inside the sops file. Push it with scripts/gh-secrets-sync.sh."
