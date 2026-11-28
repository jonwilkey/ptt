#!/usr/bin/env bash
# Test for secrets-fill-local.sh and new-release-keystore.sh. Uses the real sops with a throwaway
# age key on a synthetic file, sample tfvars/site.yml, and a fake tofu on PATH (init/output are
# faked; `console` is delegated to the real tofu, which touches no state or network). keytool is
# real. Needs sops, age-keygen, tofu and keytool; skips (exit 0) when one is missing. CI's script
# job has none of them, so this runs there as a skip: it is a local check (run it before pushing).
# Usage: scripts/test-secrets-fill-local.sh   (called by scripts/test-scripts.sh)
# Exit codes: 0 all passed or skipped, 1 a check failed.

set -u

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
for t in sops age-keygen tofu keytool python3; do
  command -v "$t" >/dev/null 2>&1 || { echo "skip secrets-fill tests ($t not installed)"; exit 0; }
done
real_tofu=$(command -v tofu)
real_sops=$(command -v sops)

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }
check() {
  local label=$1
  shift
  if "$@"; then ok "$label"; else bad "$label"; fi
}
# shellcheck disable=SC2317,SC2329  # called indirectly through check
has() { printf '%s\n' "$1" | grep -Eq -- "$2"; }
# shellcheck disable=SC2317,SC2329
hasnt() { ! printf '%s\n' "$1" | grep -Eq -- "$2"; }

# ---- throwaway age key and a synthetic sops file ------------------------------------------
age-keygen -o "$tmp/key.txt" >/dev/null 2>&1
pub=$(age-keygen -y "$tmp/key.txt")
export SOPS_AGE_KEY_FILE="$tmp/key.txt"
mkdir -p "$tmp/root/infra/secrets" "$tmp/bin" "$tmp/files" "$tmp/home"
export PTT_REPO_ROOT="$tmp/root"
export PTT_SOPS_FILE="$tmp/root/infra/secrets/github.sops.yaml"

cat >"$tmp/plain.yaml" <<'YAML'
TOFU_STATE_BUCKET: ""
TOFU_ZONE_NAME: ""
TOFU_RECORD_NAME: ""
TOFU_ADMIN_USERS: ""
ANSIBLE_SITE_VARS: ""
AWS_TOFU_PLAN_ROLE_ARN: ""
AWS_TOFU_APPLY_ROLE_ARN: ""
PTT_FIREBASE_PROJECT_ID: ""
PTT_FIREBASE_APP_ID: ""
PTT_FIREBASE_API_KEY: ""
PTT_FIREBASE_SENDER_ID: "already-there"
ANDROID_KEYSTORE_BASE64: ""
ANDROID_KEYSTORE_PASSWORD: ""
ANDROID_KEY_ALIAS: ""
ANDROID_KEY_PASSWORD: ""
ANDROID_SIGNING_CERT_SHA256: ""
YAML
fresh_sops() { sops -e --config /dev/null --age "$pub" --input-type yaml --output-type yaml "$tmp/plain.yaml" >"$PTT_SOPS_FILE"; }
# get NAME: print the decrypted value with no added newline.
get() {
  sops -d --output-type json "$PTT_SOPS_FILE" | python3 -I -c '
import json, sys
sys.stdout.write(json.load(sys.stdin)[sys.argv[1]])' "$1"
}

# ---- sample sources -----------------------------------------------------------------------
boot="$tmp/root/infra/tofu/bootstrap"
prod="$tmp/root/infra/tofu/prod"
mkdir -p "$boot" "$prod" "$tmp/root/infra/ansible/inventory/group_vars/prod"
export PTT_BOOTSTRAP_TFVARS="$boot/terraform.tfvars"
export PTT_PROD_TFVARS="$prod/terraform.tfvars"
export PTT_SITE_VARS="$tmp/root/infra/ansible/inventory/group_vars/prod/site.yml"
export PTT_BACKEND_HCL="$tmp/root/infra/tofu/backend.hcl"
export PTT_GRADLE_PROPERTIES="$tmp/home/gradle.properties"
cat >"$PTT_BOOTSTRAP_TFVARS" <<'HCL'
# sample, example.com placeholders only
state_bucket_name = "example-ptt-tofu-state"
zone_name         = "example.com"
record_name       = "ptt"
github_repository = "example/ptt"
HCL
cat >"$PTT_PROD_TFVARS" <<'HCL'
zone_name   = "example.com"
record_name = "ptt"
admin_users = [
  {
    name            = "zed"
    ssh_public_keys = ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexample zed@example.com"]
  },
  {
    name            = "amy"
    ssh_public_keys = ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIsecond amy@example.com"]
  },
]
HCL
# shellcheck disable=SC2016  # literal $ in the sample
printf 'ptt_domain: ptt.example.com\nnote: "quote \\" and $dollar {{ braces }}"\n\n  # trailing\n' >"$PTT_SITE_VARS"
printf 'backend = "sample"\n' >"$PTT_BACKEND_HCL"
cat >"$PTT_GRADLE_PROPERTIES" <<'EOF'
org.gradle.jvmargs=-Xmx1g
ptt.firebase.project-id=gradle-proj
ptt.firebase.app-id=1:111:android:gradleapp
ptt.firebase.api-key=GRADLEKEY-xyz
ptt.firebase.sender-id=111
EOF
cat >"$tmp/files/google-services.json" <<'JSON'
{
  "project_info": {"project_number": "222", "project_id": "gs-proj"},
  "client": [{
    "client_info": {"mobilesdk_app_id": "1:222:android:gsapp",
                    "android_client_info": {"package_name": "com.example.ptt"}},
    "api_key": [{"current_key": "GSKEY-abc"}]
  }]
}
JSON
cat >"$tmp/files/gs-multi.json" <<'JSON'
{
  "project_info": {"project_number": "333", "project_id": "multi-proj"},
  "client": [
    {"client_info": {"mobilesdk_app_id": "1:333:android:one",
                     "android_client_info": {"package_name": "com.example.one"}},
     "api_key": [{"current_key": "KEY-one"}]},
    {"client_info": {"mobilesdk_app_id": "1:333:android:two",
                     "android_client_info": {"package_name": "com.example.two"}},
     "api_key": [{"current_key": "KEY-two"}]}
  ]
}
JSON
# The bootstrap module as the admin has it: sources, a lock file, and things that must not be used.
printf 'terraform {}\n' >"$boot/main.tf"
printf '# lock\n' >"$boot/.terraform.lock.hcl"
printf 'override\n' >"$boot/override.tf"
printf 'override\n' >"$boot/local_override.tf"
printf '{}\n' >"$boot/terraform.tfstate"
printf '{}\n' >"$boot/terraform.tfstate.backup"
mkdir -p "$boot/.terraform"

# ---- fake tofu ----------------------------------------------------------------------------
export FAKE_LOG="$tmp/tofu.log"
export REAL_TOFU="$real_tofu"
cat >"$tmp/bin/tofu" <<'SH'
#!/bin/sh
# console: the real tofu (pure evaluation). init/output: faked and logged, never any state.
case "$1" in
  console) exec "$REAL_TOFU" "$@" ;;
esac
echo "TF_DATA_DIR=${TF_DATA_DIR:-unset} $*" >>"$FAKE_LOG"
d=${1#-chdir=}
echo "FILES $(ls -A "$d" | tr '\n' ' ')" >>"$FAKE_LOG"
echo "ENV ws=${TF_WORKSPACE:-} args=${TF_CLI_ARGS:-}${TF_CLI_ARGS_init:-} enc=${TF_ENCRYPTION:-} cfg=${TF_CLI_CONFIG_FILE:-}" >>"$FAKE_LOG"
case "$*" in
  *" init "*) [ -n "${FAKE_TOFU_FAIL_INIT:-}" ] && exit 1; exit 0 ;;
  *"output -no-color -raw plan_role_arn") printf 'arn:aws:iam::123456789012:role/example-plan' ;;
  *"output -no-color -raw apply_role_arn") printf 'arn:aws:iam::123456789012:role/example-apply' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$tmp/bin/tofu"
# fake sops: fails the write of one field when asked, otherwise the real sops.
export REAL_SOPS="$real_sops"
cat >"$tmp/bin/sops" <<'SH'
#!/bin/sh
case "$1 $*" in
  "set "*) [ -n "${FAKE_SOPS_FAIL_FIELD:-}" ] && case "$*" in *"\"$FAKE_SOPS_FAIL_FIELD\""*) exit 1 ;; esac ;;
esac
exec "$REAL_SOPS" "$@"
SH
chmod +x "$tmp/bin/sops"
export PATH="$tmp/bin:$PATH"

fill="$here/secrets-fill-local.sh"
ks="$here/new-release-keystore.sh"

# ---- fill: default run --------------------------------------------------------------------
fresh_sops
out=$(TF_WORKSPACE=evil TF_CLI_ARGS=-x TF_CLI_ARGS_init=-y TF_ENCRYPTION=z TF_CLI_CONFIG_FILE=/nope "$fill" 2>&1)
rc=$?
check "fill exits 0 (rc=$rc)" test "$rc" -eq 0
check "bucket set" has "$out" '^TOFU_STATE_BUCKET: set$'
check "bucket value" test "$(get TOFU_STATE_BUCKET)" = "example-ptt-tofu-state"
check "zone value" test "$(get TOFU_ZONE_NAME)" = "example.com"
check "record value" test "$(get TOFU_RECORD_NAME)" = "ptt"
want_admin='[{"name":"zed","ssh_public_keys":["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexample zed@example.com"]},{"name":"amy","ssh_public_keys":["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIsecond amy@example.com"]}]'
check "admin users one-line compact JSON, list order kept, object keys sorted" test "$(get TOFU_ADMIN_USERS)" = "$want_admin"
get ANSIBLE_SITE_VARS >"$tmp/site.got"
check "site.yml byte-exact (incl. trailing newline and odd characters)" cmp -s "$PTT_SITE_VARS" "$tmp/site.got"
check "plan role arn" test "$(get AWS_TOFU_PLAN_ROLE_ARN)" = "arn:aws:iam::123456789012:role/example-plan"
check "apply role arn" test "$(get AWS_TOFU_APPLY_ROLE_ARN)" = "arn:aws:iam::123456789012:role/example-apply"
check "firebase from gradle.properties" test "$(get PTT_FIREBASE_API_KEY)" = "GRADLEKEY-xyz"
check "firebase app id from gradle.properties" test "$(get PTT_FIREBASE_APP_ID)" = "1:111:android:gradleapp"
check "non-empty field skipped" has "$out" '^PTT_FIREBASE_SENDER_ID: already set \(skipped\)$'
check "skipped field untouched" test "$(get PTT_FIREBASE_SENDER_ID)" = "already-there"
check "output never shows a value" hasnt "$out" 'example-ptt|GRADLEKEY|arn:aws|ssh-ed25519|ptt\.example\.com'
check "init is read-only against the backend config, lockfile readonly" \
  grep -Eq -- "-chdir=/[^ ]*ptt-fill-[^ ]*/bootstrap-mod init -input=false -no-color -lock=false -lockfile=readonly -backend-config=$PTT_BACKEND_HCL" "$FAKE_LOG"
check "tofu runs on a copy, not in the module dir" test "$(grep -c -- "-chdir=$boot" "$FAKE_LOG")" -eq 0
files=$(sed -n 's/^FILES //p' "$FAKE_LOG" | head -n1)
check "copy has the .tf files and the lock file" has "$files" '^\.terraform\.lock\.hcl main\.tf *$'
check "copy has no override files, state or .terraform" hasnt "$files" 'override|tfstate|^\.terraform '
check "TF_* redirection removed from tofu's env" test "$(grep -c '^ENV ws= args= enc= cfg=$' "$FAKE_LOG")" -eq 3
check "separate TF_DATA_DIR" grep -Eq -- 'TF_DATA_DIR=/[^ ]*ptt-fill-[^ ]*/bootstrap-data ' "$FAKE_LOG"
dd=$(sed -n 's/^TF_DATA_DIR=\([^ ]*\) .*/\1/p' "$FAKE_LOG" | head -n1)
check "TF_DATA_DIR removed afterwards" test ! -e "$dd"
check "no tofu apply/plan/state" test "$(grep -Ec ' (apply|plan|state|import|destroy)( |$)' "$FAKE_LOG")" -eq 0
check "no value in tofu argv" test "$(grep -Ec 'example-ptt|ssh-ed25519' "$FAKE_LOG")" -eq 0

# ---- fill: second run is idempotent; --force overwrites -----------------------------------
out=$("$fill" 2>&1)
check "second run skips everything" test "$(printf '%s\n' "$out" | grep -c 'already set (skipped)')" -eq 11
: >"$FAKE_LOG"
cp "$PTT_BOOTSTRAP_TFVARS" "$tmp/bootstrap.keep"
cp "$PTT_PROD_TFVARS" "$tmp/prod.keep"
sed -i 's/^record_name .*/record_name = "ptt2"/' "$PTT_BOOTSTRAP_TFVARS" "$PTT_PROD_TFVARS"
out=$("$fill" --force --only TOFU_RECORD_NAME 2>&1)
check "--force only does the named field" test "$(printf '%s\n' "$out" | wc -l)" -eq 1
check "--force overwrites" test "$(get TOFU_RECORD_NAME)" = "ptt2"
check "--only skips tofu init when no ARN field is chosen" test ! -s "$FAKE_LOG"
cp "$tmp/bootstrap.keep" "$PTT_BOOTSTRAP_TFVARS"
out=$("$fill" --force --only TOFU_RECORD_NAME 2>&1); rc=$?
check "record mismatch with bootstrap is an error" has "$out" '^TOFU_RECORD_NAME: ERROR record_name differs between'
check "mismatch exits 1" test "$rc" -eq 1
check "mismatch leaves the old value" test "$(get TOFU_RECORD_NAME)" = "ptt2"
cp "$tmp/prod.keep" "$PTT_PROD_TFVARS"

# ---- fill: missing sources, google-services, failures -------------------------------------
fresh_sops
rm -f "$PTT_BOOTSTRAP_TFVARS" "$PTT_SITE_VARS" "$PTT_GRADLE_PROPERTIES"
printf 'zone_name = "example.com"\nrecord_name = "ptt"\n' >"$PTT_PROD_TFVARS"
out=$("$fill" --google-services "$tmp/files/google-services.json" 2>&1)
rc=$?
check "missing sources exit 0 (rc=$rc)" test "$rc" -eq 0
check "missing bootstrap tfvars reported" has "$out" '^TOFU_STATE_BUCKET: source missing: .*infra/tofu/bootstrap/terraform.tfvars'
check "missing site.yml reported" has "$out" '^ANSIBLE_SITE_VARS: source missing: .*site.yml'
check "admin_users absent from tfvars reported" has "$out" '^TOFU_ADMIN_USERS: source missing: .*admin_users not set'
check "zone without a bootstrap file is fine" has "$out" '^TOFU_ZONE_NAME: set$'
check "google-services project id" test "$(get PTT_FIREBASE_PROJECT_ID)" = "gs-proj"
check "google-services app id" test "$(get PTT_FIREBASE_APP_ID)" = "1:222:android:gsapp"
check "google-services api key" test "$(get PTT_FIREBASE_API_KEY)" = "GSKEY-abc"
check "google-services sender id is the project number" test "$(get PTT_FIREBASE_SENDER_ID)" = "already-there"
out=$("$fill" --only PTT_FIREBASE_APP_ID --force 2>&1)
check "no google-services and no gradle.properties is reported" has "$out" '^PTT_FIREBASE_APP_ID: source missing: .*gradle.properties'

: >"$FAKE_LOG"
out=$(FAKE_TOFU_FAIL_INIT=1 "$fill" --force --only AWS_TOFU_PLAN_ROLE_ARN,AWS_TOFU_APPLY_ROLE_ARN 2>&1)
rc=$?
check "tofu init failure is an ERROR" has "$out" '^AWS_TOFU_PLAN_ROLE_ARN: ERROR tofu init of bootstrap failed'
check "tofu failure exits 1" test "$rc" -eq 1
check "failed init is not retried for the second ARN" test "$(grep -c ' init ' "$FAKE_LOG")" -eq 1
check "second ARN reports the same failure" has "$out" '^AWS_TOFU_APPLY_ROLE_ARN: ERROR tofu init of bootstrap failed'

# no tofu binary: only the tofu-backed fields fail
mkdir -p "$tmp/bin2"
for t in sops python3 dirname; do ln -sf "$(command -v "$t")" "$tmp/bin2/$t"; done
out=$(PATH="$tmp/bin2" "$(command -v bash)" "$fill" --force --only PTT_FIREBASE_APP_ID --google-services "$tmp/files/google-services.json" 2>&1)
check "--only without tofu still works for non-tofu fields" has "$out" '^PTT_FIREBASE_APP_ID: set$'
out=$(PATH="$tmp/bin2" "$(command -v bash)" "$fill" --force --only AWS_TOFU_PLAN_ROLE_ARN 2>&1)
check "missing tofu is a per-field ERROR" has "$out" '^AWS_TOFU_PLAN_ROLE_ARN: ERROR cannot run tofu'

# google-services.json with several clients
out=$("$fill" --force --only PTT_FIREBASE_APP_ID --google-services "$tmp/files/gs-multi.json" 2>&1)
rc=$?
check "several clients without a package is an ERROR" has "$out" '^PTT_FIREBASE_APP_ID: ERROR .*com\.example\.one, com\.example\.two.*--firebase-package'
check "several clients exits 1" test "$rc" -eq 1
out=$("$fill" --force --only PTT_FIREBASE_APP_ID,PTT_FIREBASE_API_KEY --google-services "$tmp/files/gs-multi.json" --firebase-package com.example.two 2>&1)
check "package picks the client" has "$out" '^PTT_FIREBASE_APP_ID: set$'
check "picked client app id" test "$(get PTT_FIREBASE_APP_ID)" = "1:333:android:two"
check "picked client api key" test "$(get PTT_FIREBASE_API_KEY)" = "KEY-two"
out=$("$fill" --force --only PTT_FIREBASE_APP_ID --google-services "$tmp/files/gs-multi.json" --firebase-package com.nope 2>&1)
check "unknown package lists the available ones" has "$out" '^PTT_FIREBASE_APP_ID: ERROR no client with package com\.nope.*com\.example\.one'
"$fill" --only NOPE >/dev/null 2>&1
check "--only unknown name exits 2" test $? -eq 2
"$fill" --bogus >/dev/null 2>&1
check "bad flag exits 2" test $? -eq 2

# ---- release keystore ---------------------------------------------------------------------
fresh_sops
out=$("$ks" 2>&1)
rc=$?
check "keystore script exits 0 (rc=$rc)" test "$rc" -eq 0
get ANDROID_KEYSTORE_BASE64 | base64 -d >"$tmp/out.jks" 2>/dev/null
pw=$(get ANDROID_KEYSTORE_PASSWORD)
check "password is 32 alphanumerics" has "$pw" '^[A-Za-z0-9]{32}$'
check "alias is ptt" test "$(get ANDROID_KEY_ALIAS)" = "ptt"
check "key password left empty" test -z "$(get ANDROID_KEY_PASSWORD)"
listing=$(PTT_T=$pw keytool -list -v -alias ptt -keystore "$tmp/out.jks" -storepass:env PTT_T 2>&1)
check "stored keystore opens with the stored password" has "$listing" 'Alias name: ptt'
check "RSA 4096" has "$listing" '4096-bit RSA'
check "subject CN=Family PTT" has "$listing" 'Owner: CN=Family PTT'
sha256=$(printf '%s\n' "$listing" | sed -n 's/^[[:space:]]*SHA256:[[:space:]]*//p' | head -n1)
check "cert sha256 stored in colon format" test "$(get ANDROID_SIGNING_CERT_SHA256)" = "$sha256"
check "cert sha256 shape" has "$sha256" '^([0-9A-F]{2}:){31}[0-9A-F]{2}$'
check "prints SHA-256" has "$out" "^SHA-256: $sha256\$"
check "prints SHA-1" has "$out" '^SHA-1: +([0-9A-F]{2}:){19}[0-9A-F]{2}$'
check "output has no password or keystore" hasnt "$out" "$pw|MII"

out=$("$ks" 2>&1)
rc=$?
check "second run refuses (rc=$rc)" test "$rc" -eq 1
check "refusal explains why" has "$out" 'breaks updates for every phone'
check "refusal keeps the keystore" test "$(get ANDROID_KEYSTORE_PASSWORD)" = "$pw"
"$ks" --force >/dev/null 2>&1

# a failing later write must not leave BASE64 set: a rerun has to be allowed
fresh_sops
out=$(FAKE_SOPS_FAIL_FIELD=ANDROID_SIGNING_CERT_SHA256 "$ks" 2>&1)
check "failed write exits 1" test $? -eq 1
check "BASE64 stays empty after a failed later write" test -z "$(get ANDROID_KEYSTORE_BASE64)"
out=$("$ks" 2>&1)
check "rerun after a failed write is allowed" test $? -eq 0
check "rerun stores the keystore" test -n "$(get ANDROID_KEYSTORE_BASE64)"
"$ks" --force >/dev/null 2>&1
check "no --force flag (exit 2)" test $? -eq 2
check "no leftover temp dirs" test -z "$(find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'ptt-fill-*' -newer "$tmp/key.txt" 2>/dev/null)"

exit "$fail"
