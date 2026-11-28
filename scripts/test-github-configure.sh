#!/usr/bin/env bash
# Test for github-configure.sh against a stateful fake gh and a fake sops on PATH.
# Usage: scripts/test-github-configure.sh   (called by scripts/test-scripts.sh)
# Exit codes: 0 all passed, 1 a check failed.

set -u

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

mkdir -p "$tmp/bin"
export FAKE_STATE="$tmp/state.json" FAKE_LOG="$tmp/gh.log"
export PTT_INVENTORY="$tmp/inv.yaml"
export PTT_SOPS_FILE="$tmp/github.sops.yaml"
: >"$PTT_SOPS_FILE"

cat >"$PTT_INVENTORY" <<'YAML'
M1: {kind: secret, scopes: [production, maintenance], required: true, source: x}
M2: {kind: secret, scopes: [maintenance], required: true, source: x}
M3: {kind: secret, scopes: [maintenance], required: false, source: x}
P1: {kind: secret, scopes: [production], required: true, source: x}
YAML

cat >"$tmp/bin/sops" <<'SH'
#!/bin/sh
[ -n "${FAKE_SOPS_FAIL:-}" ] && exit 1
printf '{"GITHUB_ADMIN_LOGINS":"%s"}' "${FAKE_ADMINS:-}"
SH

# A stateful fake: FAKE_MODE=default is a fresh repo, full matches settings.yaml. Every request is
# logged as "R METHOD path" (read) or "W METHOD path body" (write).
cat >"$tmp/bin/gh" <<'PY'
#!/usr/bin/env python3
import json, os, sys

SF, LOG = os.environ["FAKE_STATE"], os.environ["FAKE_LOG"]
CHECKS = ["server", "server-image", "actionlint", "osv-scanner", "gitleaks",
          "OpenTofu fmt and validate", "Ansible (syntax check, ansible-lint)", "compose-smoke"]
IDS = {"example": 100, "a": 101, "b": 102}


def rev(ids):
    return [{"type": "User", "reviewer": {"id": i, "login": f"u{i}"}} for i in ids]


def env(reviewers, prevent=False):
    rules = [{"type": "branch_policy"}]
    if reviewers:
        rules.append({"type": "required_reviewers", "prevent_self_review": prevent,
                      "reviewers": rev(reviewers)})
    return {"protection_rules": rules,
            "deployment_branch_policy": {"protected_branches": False,
                                         "custom_branch_policies": True}}


def init(full):
    chk = CHECKS + (["waivers"] if full else [])
    s = {
        "repo": {"allow_squash_merge": full, "allow_merge_commit": False},
        "wf": {"default_workflow_permissions": "read" if full else "write",
               "can_approve_pull_request_reviews": full},
        "acts": {"enabled": True, "allowed_actions": "all" if full else "selected"},
        "fork": {"approval_policy": "all_external_contributors" if full else "first_time"},
        "prot": {
            "required_status_checks": {"strict": full, "contexts": chk,
                                       "checks": [{"context": c, "app_id": 15368} for c in chk]},
            "required_pull_request_reviews": {"required_approving_review_count": 0},
            "enforce_admins": {"enabled": True},
            "required_linear_history": {"enabled": True},
            "required_conversation_resolution": {"enabled": True},
            "allow_force_pushes": {"enabled": False}, "allow_deletions": {"enabled": False},
            "block_creations": {"enabled": False}, "lock_branch": {"enabled": False},
            "allow_fork_syncing": {"enabled": False},
        },
        "rulesets": [], "envs": {}, "pol": {}, "nid": 500,
        # M1/M2 are pre-seeded so the workflow gate only sees a missing environment in default mode when FAKE_NO_MAINT_SECRETS clears them.
        "secrets": {"maintenance": ["M1", "M2"], "": ["HC_PING_KEY"]},
        "wfs": {"weekly-maintenance": "disabled_manually", "nightly-security": "disabled_manually"},
    }
    if full:
        s["rulesets"] = [{"id": 7, "name": "release tags", "target": "tag", "enforcement": "active",
            "conditions": {"ref_name": {"include": ["refs/tags/server-v*", "refs/tags/android-v*"],
                                        "exclude": []}},
            "rules": [{"type": "update"}, {"type": "deletion"}],
            "bypass_actors": [{"actor_id": 5, "actor_type": "RepositoryRole",
                               "bypass_mode": "always"}]}]
        s["envs"] = {"production": env([100]), "release": env([100]), "maintenance": env([])}
        s["pol"] = {
            "production": [("main", "branch"), ("server-v*", "tag"), ("android-v*", "tag")],
            "release": [("main", "branch"), ("android-v*", "tag")],
            "maintenance": [("main", "branch")]}
    else:
        s["envs"] = {"production": env([100], True)}
        s["pol"] = {"production": [("main", "branch"), ("server-v*", "tag"), ("dev", "branch")]}
    s["pol"] = {k: [{"id": i + 1, "name": n, "type": t} for i, (n, t) in enumerate(v)]
                for k, v in s["pol"].items()}
    if os.environ.get("FAKE_MISSING_SECRET"):
        s["secrets"]["maintenance"].remove(os.environ["FAKE_MISSING_SECRET"])
    if os.environ.get("FAKE_NO_MAINT_SECRETS"):
        s["secrets"]["maintenance"] = []
    if os.environ.get("FAKE_NO_HC"):
        s["secrets"][""] = []
    if os.environ.get("FAKE_WF_ACTIVE"):
        s["wfs"] = {k: "active" for k in s["wfs"]}
    return s


def log(line):
    with open(LOG, "a") as f:
        f.write(line + "\n")


def die404():
    print("gh: Not Found (HTTP 404)", file=sys.stderr)
    sys.exit(1)


def out(o):
    print(json.dumps(o))
    sys.exit(0)


if not os.path.exists(SF):
    json.dump(init(os.environ.get("FAKE_MODE") == "full"), open(SF, "w"))
st = json.load(open(SF))
a = sys.argv[1:]


def save():
    json.dump(st, open(SF, "w"))


if a[:2] == ["repo", "view"]:
    print("example/ptt")
    sys.exit(0)
if a[:2] == ["secret", "list"]:
    e = a[a.index("--env") + 1] if "--env" in a else ""
    out([{"name": n} for n in st["secrets"].get(e, [])])
if a[:2] == ["workflow", "enable"]:
    log(f"W ENABLE {a[2]}")
    st["wfs"][a[2].removesuffix(".yml")] = "active"
    save()
    sys.exit(0)
if a[0] != "api":
    sys.exit(1)
method, body, path = "GET", None, None
i = 1
while i < len(a):
    if a[i] == "-X":
        method = a[i + 1]
        i += 2
    elif a[i] in ("--input", "-q"):
        i += 2
        if a[i - 2] == "--input":
            body = json.load(sys.stdin)
    else:
        path = a[i]
        i += 1
if path.startswith("users/"):
    log(f"R GET {path}")
    print(IDS[path[6:]])
    sys.exit(0)
pre = "repos/example/ptt"
assert path.startswith(pre), path
p = path[len(pre):].lstrip("/")
if method == "GET":
    log(f"R GET {p}")
else:
    log(f"W {method} {p} {json.dumps(body, sort_keys=True)}")
parts = p.split("/")
if p == "":
    if method == "PATCH":
        st["repo"].update(body)
        save()
    out(st["repo"])
if p == "actions/permissions/workflow":
    if method == "PUT":
        st["wf"].update(body)
        save()
        sys.exit(0)
    out(st["wf"])
if p == "actions/permissions":
    if method == "PUT":
        st["acts"].update(body)
        save()
        sys.exit(0)
    out(st["acts"])
if p == "actions/permissions/fork-pr-contributor-approval":
    if os.environ.get("FAKE_NO_FORK"):
        die404()
    if method == "PUT":
        st["fork"].update(body)
        save()
        sys.exit(0)
    out(st["fork"])
if p == "branches/main/protection":
    if method == "PUT":
        r = body["required_status_checks"]
        pr = {"strict": r["strict"], "contexts": [c["context"] for c in r["checks"]],
              "checks": r["checks"]} if r else None
        new = {"required_status_checks": pr, "enforce_admins": {"enabled": body["enforce_admins"]}}
        if body["required_pull_request_reviews"] is not None:
            new["required_pull_request_reviews"] = body["required_pull_request_reviews"]
        for k, v in body.items():
            if isinstance(v, bool) and k != "enforce_admins":
                new[k] = {"enabled": v}
        st["prot"] = new
        save()
        sys.exit(0)
    out(st["prot"])
if p == "rulesets":
    if method == "POST":
        st["nid"] += 1
        st["rulesets"].append(dict(body, id=st["nid"]))
        save()
        out({"id": st["nid"]})
    out([{"id": r["id"], "name": r["name"], "target": r["target"]} for r in st["rulesets"]])
if parts[0] == "rulesets":
    rid = int(parts[1])
    if method == "PUT":
        st["rulesets"] = [dict(body, id=rid) if r["id"] == rid else r for r in st["rulesets"]]
        save()
        sys.exit(0)
    out(next(r for r in st["rulesets"] if r["id"] == rid))
if parts[0] == "environments":
    name = parts[1]
    if len(parts) == 2:
        if method == "PUT":
            e = env([r["id"] for r in body["reviewers"]], body["prevent_self_review"])
            e["deployment_branch_policy"] = body["deployment_branch_policy"]
            st["envs"][name] = e
            st["pol"].setdefault(name, [])
            save()
            sys.exit(0)
        if name not in st["envs"]:
            die404()
        out(st["envs"][name])
    if parts[2] == "deployment-branch-policies":
        lst = st["pol"].setdefault(name, [])
        if method == "POST":
            st["nid"] += 1
            lst.append({"id": st["nid"], "name": body["name"], "type": body["type"]})
            save()
            out({"id": st["nid"]})
        if method == "DELETE":
            st["pol"][name] = [x for x in lst if x["id"] != int(parts[3])]
            save()
            sys.exit(0)
        out({"total_count": len(lst), "branch_policies": lst})
if parts[0] == "actions" and parts[1] == "workflows":
    n = parts[2].removesuffix(".yml")
    if n not in st["wfs"]:
        die404()
    out({"name": n, "state": st["wfs"][n]})
print(f"fake gh: unhandled {method} {p}", file=sys.stderr)
sys.exit(1)
PY
chmod +x "$tmp/bin/sops" "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

cfg="$here/github-configure.sh"

# check <label> <command...>: ok when the command succeeds.
check() {
  local label=$1
  shift
  if "$@"; then ok "$label"; else bad "$label"; fi
}
# shellcheck disable=SC2317,SC2329  # called indirectly through check
has() { printf '%s\n' "$1" | grep -Eq -- "$2"; }
# shellcheck disable=SC2317,SC2329
hasnt() { ! printf '%s\n' "$1" | grep -Eq -- "$2"; }
# shellcheck disable=SC2317,SC2329
loghas() { grep -Eq -- "$1" "$FAKE_LOG"; }
writes() { grep -c '^W ' "$FAKE_LOG" || true; }
reset() { rm -f "$FAKE_STATE" "$FAKE_LOG"; : >"$FAKE_LOG"; }
# shellcheck disable=SC2317,SC2329
# jq-less body check: logline <regex> <python expr over body b>
body_ok() {
  grep -E -- "$1" "$FAKE_LOG" | tail -n1 | sed -E 's/^W [A-Z]+ [^ ]+ //' |
    python3 -I -c 'import json,sys; b=json.load(sys.stdin); sys.exit(0 if eval(sys.argv[1]) else 1)' "$2"
}

# --- report on a fresh repo
reset
export FAKE_MODE=default
report=$("$cfg" 2>&1)
rc=$?
check "default report exits non-zero (rc=$rc)" test "$rc" -ne 0
check "report writes nothing" test "$(writes)" -eq 0
check "squash merge listed" has "$report" 'allow_squash_merge +OUT OF DATE'
check "workflow permission listed" has "$report" 'default_workflow_permissions +OUT OF DATE'
check "allowed actions listed" has "$report" 'allowed_actions +OUT OF DATE'
check "fork approval listed" has "$report" 'fork_pr_approval +OUT OF DATE'
check "strict listed" has "$report" 'strict \(up to date\) +OUT OF DATE'
check "waivers missing listed" has "$report" "required checks +OUT OF DATE .*missing \['waivers'\]"
check "ruleset listed" has "$report" "ruleset 'release tags' +OUT OF DATE"
check "missing environment listed" has "$report" 'environments:release +environment +OUT OF DATE'
check "extra policy listed" has "$report" 'branch policy dev +OUT OF DATE'
check "missing tag policy listed" has "$report" 'tag policy android-v\* +OUT OF DATE'
check "workflow blocked on missing env" has "$report" 'weekly-maintenance +BLOCKED .*maintenance does not exist'
check "report names no admin login" hasnt "$report" 'u100|"example"'
check "report summary" has "$report" 'out of date or blocked; run with --apply'

# --- fully configured
reset
rm -f "$FAKE_STATE"
export FAKE_MODE=full FAKE_WF_ACTIVE=1
report=$("$cfg" 2>&1)
rc=$?
check "configured report exits 0 (rc=$rc)" test "$rc" -eq 0
check "configured report writes nothing" test "$(writes)" -eq 0
check "configured report says up to date" has "$report" 'all settings up to date'
unset FAKE_WF_ACTIVE

# --- apply, then apply again
reset
export FAKE_MODE=default FAKE_ADMINS="" FAKE_WF_ACTIVE=
unset FAKE_WF_ACTIVE
out=$("$cfg" --apply 2>&1)
rc=$?
check "apply exits 0 (rc=$rc)" test "$rc" -eq 0
check "apply repo PATCH" loghas '^W PATCH  \{"allow_squash_merge": true\}'
check "apply workflow permissions" loghas '^W PUT actions/permissions/workflow \{"can_approve_pull_request_reviews": true, "default_workflow_permissions": "read"\}'
check "apply allowed actions" loghas '^W PUT actions/permissions \{"allowed_actions": "all", "enabled": true\}'
check "apply fork approval" loghas '^W PUT actions/permissions/fork-pr-contributor-approval'
check "apply protection" loghas '^W PUT branches/main/protection '
check "apply ruleset POST" loghas '^W POST rulesets '
check "apply production env" loghas '^W PUT environments/production '
check "apply release env" loghas '^W PUT environments/release '
check "apply maintenance env" loghas '^W PUT environments/maintenance '
check "apply enabled weekly-maintenance" loghas '^W ENABLE weekly-maintenance.yml'
check "apply enabled nightly-security" loghas '^W ENABLE nightly-security.yml'
check "apply write count" test "$(writes)" -eq 16
check "apply prints changes" has "$out" 'changed \[branch\]: branch protection on main'
check "apply prints next step" has "$out" 'next: scripts/gh-secrets-sync.sh --apply'
: >"$FAKE_LOG"
out=$("$cfg" --apply 2>&1)
rc=$?
check "second apply exits 0 (rc=$rc)" test "$rc" -eq 0
check "second apply writes nothing" test "$(writes)" -eq 0
check "second apply prints no next step" hasnt "$out" 'next:'
: >"$FAKE_LOG"
"$cfg" >/dev/null 2>&1
check "report after apply exits 0" test "$?" -eq 0

# --- protection body
reset
"$cfg" --apply --only branch >/dev/null 2>&1
P='^W PUT branches/main/protection '
check "protection keeps required_linear_history" body_ok "$P" 'b["required_linear_history"] is True'
check "protection keeps enforce_admins" body_ok "$P" 'b["enforce_admins"] is True'
check "protection keeps conversation resolution" body_ok "$P" 'b["required_conversation_resolution"] is True'
check "protection strict true" body_ok "$P" 'b["required_status_checks"]["strict"] is True'
check "protection adds waivers" body_ok "$P" 'any(c["context"] == "waivers" for c in b["required_status_checks"]["checks"])'
check "protection keeps app id" body_ok "$P" 'b["required_status_checks"]["checks"][0]["app_id"] == 15368'
check "protection waivers gets the shared app id" body_ok "$P" '[c["app_id"] for c in b["required_status_checks"]["checks"] if c["context"] == "waivers"] == [15368]'
check "protection has nine checks" body_ok "$P" 'len(b["required_status_checks"]["checks"]) == 9'
check "protection keeps pull request" body_ok "$P" 'b["required_pull_request_reviews"] is not None'
check "protection forbids force push" body_ok "$P" 'b["allow_force_pushes"] is False and b["allow_deletions"] is False'

# --- ruleset body
reset
"$cfg" --apply --only tag-ruleset >/dev/null 2>&1
P='^W POST rulesets '
check "ruleset has update and deletion only" body_ok "$P" '[r["type"] for r in b["rules"]] == ["update", "deletion"]'
check "ruleset targets both tag patterns" body_ok "$P" 'b["conditions"]["ref_name"]["include"] == ["refs/tags/server-v*", "refs/tags/android-v*"] and b["target"] == "tag"'
check "ruleset admin bypass" body_ok "$P" 'b["bypass_actors"] == [{"actor_id": 5, "actor_type": "RepositoryRole", "bypass_mode": "always"}]'

# --- environment policies and admins
reset
"$cfg" --apply --only environments >/dev/null 2>&1
check "missing tag policy added as tag" loghas '^W POST environments/production/deployment-branch-policies \{"name": "android-v\*", "type": "tag"\}'
check "extra policy deleted" loghas '^W DELETE environments/production/deployment-branch-policies/3 '
check "no tag policy re-added" test "$(grep -c 'POST environments/production/deployment-branch-policies' "$FAKE_LOG")" -eq 1
check "release gets branch main" loghas '^W POST environments/release/deployment-branch-policies \{"name": "main", "type": "branch"\}'
check "release gets tag android" loghas '^W POST environments/release/deployment-branch-policies \{"name": "android-v\*", "type": "tag"\}'
check "maintenance only main" test "$(grep -c 'POST environments/maintenance/deployment-branch-policies' "$FAKE_LOG")" -eq 1
check "owner only by default" body_ok '^W PUT environments/release ' '[r["id"] for r in b["reviewers"]] == [100]'
check "maintenance has no reviewers" body_ok '^W PUT environments/maintenance ' 'b["reviewers"] == []'
check "custom policies only" body_ok '^W PUT environments/release ' 'b["deployment_branch_policy"] == {"protected_branches": False, "custom_branch_policies": True}'
check "self review stays off" body_ok '^W PUT environments/production ' 'b["prevent_self_review"] is False'
reset
FAKE_ADMINS="a,b" "$cfg" --apply --only environments >/dev/null 2>&1
check "two admins give two reviewers" body_ok '^W PUT environments/release ' '[r["id"] for r in b["reviewers"]] == [101, 102]'
reset
out=$(FAKE_ADMINS="a, b" "$cfg" --only environments 2>&1)
check "admins printed as a count" has "$out" '2 admins'
check "admin logins not printed" hasnt "$out" '(^|[^a-z])(a|b)(,|$)'

# --- workflow gate
reset
export FAKE_MODE=full
out=$(FAKE_MISSING_SECRET=M2 "$cfg" 2>&1)
rc=$?
check "missing maintenance secret blocks (rc=$rc)" test "$rc" -ne 0
check "blocked reason names secret" has "$out" 'BLOCKED .*maintenance secrets missing: M2'
reset
out=$(FAKE_MISSING_SECRET=M2 "$cfg" --apply --only workflows 2>&1)
check "blocked apply does not enable" test "$(grep -c ENABLE "$FAKE_LOG")" -eq 0
check "optional secret not required" hasnt "$out" 'M3'
reset
out=$(FAKE_NO_HC=1 "$cfg" --apply --only workflows 2>&1)
check "missing HC_PING_KEY blocks" has "$out" 'repository secrets missing: HC_PING_KEY'
check "missing HC_PING_KEY does not enable" test "$(grep -c ENABLE "$FAKE_LOG")" -eq 0
reset
out=$("$cfg" --apply --only workflows 2>&1)
rc=$?
check "gate open enables (rc=$rc)" test "$rc" -eq 0
check "enable called for both" test "$(grep -c '^W ENABLE' "$FAKE_LOG")" -eq 2
check "enable output" has "$out" 'changed \[workflows\]: enable workflow weekly-maintenance'

reset
export FAKE_MODE=default
out=$(FAKE_NO_MAINT_SECRETS=1 "$cfg" --apply --only workflows 2>&1)
rc=$?
check "no env and no secrets: apply blocked (rc=$rc)" test "$rc" -eq 1
check "no env and no secrets: reports BLOCKED" has "$out" 'weekly-maintenance +BLOCKED'
check "no env and no secrets: no enable call" test "$(grep -c ENABLE "$FAKE_LOG")" -eq 0
export FAKE_MODE=full

# --- --only
reset
export FAKE_MODE=default
"$cfg" --apply --only branch >/dev/null 2>&1
check "only branch touches branch" loghas 'branches/main/protection'
check "only branch skips others" test "$(grep -Ec 'actions|rulesets|environments|users/' "$FAKE_LOG")" -eq 0
check "only branch skips repo patch" test "$(grep -c '^W PATCH' "$FAKE_LOG")" -eq 0
reset
"$cfg" --only repo,actions >/dev/null 2>&1
check "only repo,actions skips branch" test "$(grep -Ec 'branches|rulesets|environments' "$FAKE_LOG")" -eq 0
reset
FAKE_SOPS_FAIL=1 "$cfg" --only repo >/dev/null 2>&1
check "sops not needed outside environments" loghas 'GET *$'
reset
FAKE_SOPS_FAIL=1 "$cfg" --only environments >/dev/null 2>&1
check "sops failure fails environments" test "$?" -ne 0
"$cfg" --only nonsense >/dev/null 2>&1
check "unknown area is a usage error" test "$?" -eq 2

# --- fork approval 404
reset
export FAKE_MODE=full FAKE_WF_ACTIVE=1
out=$(FAKE_NO_FORK=1 "$cfg" 2>&1)
rc=$?
check "fork 404 alone exits 0 (rc=$rc)" test "$rc" -eq 0
check "fork 404 is UNKNOWN" has "$out" 'fork_pr_approval +UNKNOWN'
check "fork 404 prints Settings path" has "$out" 'Settings > Actions > General'
reset
export FAKE_MODE=default
unset FAKE_WF_ACTIVE
out=$(FAKE_NO_FORK=1 "$cfg" 2>&1)
rc=$?
check "fork 404 still reflects other areas (rc=$rc)" test "$rc" -ne 0
check "fork 404 does not fail the run" has "$out" 'fork_pr_approval +UNKNOWN'
out=$(FAKE_NO_FORK=1 "$cfg" --apply 2>&1)
check "fork 404 apply does not fail" test "$?" -eq 0

# --- help
out=$("$cfg" --help)
check "help says report exits non-zero" has "$out" 'exits$|non-zero'

exit "$fail"
