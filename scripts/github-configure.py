#!/usr/bin/env python3
"""Helper for scripts/github-configure.sh: report or apply infra/github/settings.yaml.

Reads the decrypted sops JSON (a flat name -> value map) on stdin, only for GITHUB_ADMIN_LOGINS.
Never prints a secret value; admin logins are printed only as a count.
Run as `python3 -I`; needs PyYAML and gh on PATH.
"""
import argparse
import json
import subprocess
import sys

import yaml

AREAS = ["repo", "actions", "branch", "tag-ruleset", "environments", "workflows"]
FLAGS = [
    "required_linear_history", "allow_force_pushes", "allow_deletions", "block_creations",
    "required_conversation_resolution", "lock_branch", "allow_fork_syncing",
]
FORK_PATH = "Settings > Actions > General > Fork pull request workflows from outside collaborators"


class Fail(Exception):
    def __init__(self, area, msg):
        super().__init__(msg)
        self.area = area
        self.msg = msg


class Ctx:
    def __init__(self, repo, settings, inventory, sops, apply):
        self.repo = repo
        self.s = settings
        self.inv = inventory
        self.sops = sops
        self.apply = apply
        self.rows = []
        self.created_env = False
        self.area = ""

    # --- gh access -------------------------------------------------------------------------
    def gh(self, args, body=None):
        p = subprocess.run(
            ["gh"] + args, input=None if body is None else json.dumps(body),
            capture_output=True, text=True,
        )
        return p.returncode, p.stdout, p.stderr.strip()

    def url(self, path):
        return f"repos/{self.repo}/{path}" if path else f"repos/{self.repo}"

    def get(self, path):
        """GET repos/<repo>/<path>; None when it does not exist (404)."""
        rc, out, err = self.gh(["api", self.url(path)])
        if rc == 0:
            return json.loads(out or "null")
        if "404" in err or "Not Found" in err:
            return None
        raise Fail(self.area, f"GET {path}: {err}")

    def write(self, method, path, body=None):
        args = ["api", "-X", method, self.url(path)]
        if body is not None:
            args += ["--input", "-"]
        rc, out, err = self.gh(args, body)
        if rc != 0:
            raise Fail(self.area, f"{method} {path}: {err}")
        return json.loads(out) if out.strip().startswith(("{", "[")) else None

    def secret_names(self, env=None):
        args = ["secret", "list", "--json", "name", "-R", self.repo]
        if env:
            args += ["--env", env]
        rc, out, err = self.gh(args)
        if rc != 0:
            raise Fail(self.area, f"gh secret list: {err}")
        return {e["name"] for e in json.loads(out or "[]")}

    # --- rows ------------------------------------------------------------------------------
    def row(self, setting, want, have, status=None):
        if status is None:
            status = "OK" if want == have else "OUT OF DATE"
        r = [self.area, setting, status, f"want {want}; have {have}"]
        self.rows.append(r)
        return r

    def do(self, desc, rows, fn):
        """Apply a write when --apply; mark the rows it fixes as CHANGED."""
        if not self.apply:
            return
        fn()
        for r in rows:
            r[2] = "CHANGED"
        print(f"  changed [{self.area}]: {desc}")


def stale(rows):
    return [r for r in rows if r[2] == "OUT OF DATE"]


# --- repo ----------------------------------------------------------------------------------
def area_repo(c):
    want = c.s.get("repo") or {}
    cur = c.get("")
    rows = [c.row(k, v, cur.get(k)) for k, v in want.items()]
    bad = stale(rows)
    if bad:
        body = {k: want[k] for k in want if cur.get(k) != want[k]}
        c.do("PATCH repository " + ", ".join(body), bad, lambda: c.write("PATCH", "", body))


# --- actions -------------------------------------------------------------------------------
def area_actions(c):
    want = c.s.get("actions") or {}
    cur = c.get("actions/permissions/workflow") or {}
    keys = ["default_workflow_permissions", "can_approve_pull_request_reviews"]
    rows = [c.row(k, want[k], cur.get(k)) for k in keys if k in want]
    bad = stale(rows)
    if bad:
        body = {k: want.get(k, cur.get(k)) for k in keys}
        c.do("workflow permissions", bad,
             lambda: c.write("PUT", "actions/permissions/workflow", body))
    if "allowed_actions" in want:
        cur = c.get("actions/permissions") or {}
        r = c.row("allowed_actions", want["allowed_actions"], cur.get("allowed_actions"))
        if r[2] == "OUT OF DATE":
            body = {"enabled": cur.get("enabled", True), "allowed_actions": want["allowed_actions"]}
            c.do("allowed actions", [r], lambda: c.write("PUT", "actions/permissions", body))
    if "fork_pr_approval" in want:
        cur = c.get("actions/permissions/fork-pr-contributor-approval")
        if cur is None:
            c.row("fork_pr_approval", want["fork_pr_approval"], "endpoint not available",
                  "UNKNOWN")
            print(f"  UNKNOWN [actions]: set by hand: {FORK_PATH}: "
                  f"{want['fork_pr_approval']}")
        else:
            r = c.row("fork_pr_approval", want["fork_pr_approval"], cur.get("approval_policy"))
            if r[2] == "OUT OF DATE":
                body = {"approval_policy": want["fork_pr_approval"]}
                c.do("fork PR approval", [r], lambda: c.write(
                    "PUT", "actions/permissions/fork-pr-contributor-approval", body))


# --- branch protection ---------------------------------------------------------------------
def names(items, key):
    return [i[key] if isinstance(i, dict) else i for i in items or []]


def restriction_body(r):
    return {"users": names(r.get("users"), "login"), "teams": names(r.get("teams"), "slug"),
            "apps": names(r.get("apps"), "slug")}


def protection_body(cur, want):
    """The full PUT body: the current state with the managed keys replaced."""
    rsc = cur.get("required_status_checks") or {}
    old = {x["context"]: x.get("app_id") for x in rsc.get("checks") or []}
    for ctx in rsc.get("contexts") or []:
        old.setdefault(ctx, None)
    checks = want.get("required_checks")
    if checks is None:
        checks = list(old)
    ids = {v for v in old.values() if v is not None}
    shared = ids.pop() if len(ids) == 1 and None not in old.values() else None
    entries = []
    for name in checks:
        e = {"context": name}
        app = old.get(name, shared)
        if app is not None:
            e["app_id"] = app
        entries.append(e)
    strict = want.get("strict", rsc.get("strict", False))
    body = {"required_status_checks": {"strict": strict, "checks": entries} if entries else None}
    if want.get("require_pull_request", "required_pull_request_reviews" in cur):
        base = cur.get("required_pull_request_reviews") or {}
        pr = {k: base.get(k, d) for k, d in [
            ("dismiss_stale_reviews", False), ("require_code_owner_reviews", False),
            ("require_last_push_approval", False), ("required_approving_review_count", 0)]}
        if base.get("dismissal_restrictions"):
            pr["dismissal_restrictions"] = restriction_body(base["dismissal_restrictions"])
        if base.get("bypass_pull_request_allowances"):
            pr["bypass_pull_request_allowances"] = restriction_body(
                base["bypass_pull_request_allowances"])
        body["required_pull_request_reviews"] = pr
    else:
        body["required_pull_request_reviews"] = None
    body["enforce_admins"] = want.get(
        "enforce_admins", (cur.get("enforce_admins") or {}).get("enabled", False))
    body["restrictions"] = restriction_body(cur["restrictions"]) if cur.get("restrictions") else None
    for k in FLAGS:
        body[k] = want.get(k, (cur.get(k) or {}).get("enabled", False))
    return body


def area_branch(c):
    want = c.s.get("branch") or {}
    name = want.get("name", "main")
    path = f"branches/{name}/protection"
    cur = c.get(path)
    if cur is None:
        cur = {}
    rows = []
    rsc = cur.get("required_status_checks") or {}
    if "require_pull_request" in want:
        rows.append(c.row("require pull request", want["require_pull_request"],
                          "required_pull_request_reviews" in cur))
    if "strict" in want:
        rows.append(c.row("strict (up to date)", want["strict"], rsc.get("strict", False)))
    if "required_checks" in want:
        have = set(rsc.get("contexts") or []) | {x["context"] for x in rsc.get("checks") or []}
        need = set(want["required_checks"])
        r = c.row("required checks", f"{len(need)} checks", f"{len(have)} checks",
                  "OK" if need == have else "OUT OF DATE")
        if need != have:
            r[3] = (f"missing {sorted(need - have) or '-'}; extra {sorted(have - need) or '-'}")
        rows.append(r)
    if "enforce_admins" in want:
        rows.append(c.row("enforce_admins", want["enforce_admins"],
                          (cur.get("enforce_admins") or {}).get("enabled", False)))
    for k in FLAGS:
        if k in want:
            rows.append(c.row(k, want[k], (cur.get(k) or {}).get("enabled", False)))
    bad = stale(rows)
    if bad:
        body = protection_body(cur, want)
        c.do(f"branch protection on {name}: " + ", ".join(r[1] for r in bad), bad,
             lambda: c.write("PUT", path, body))


# --- tag ruleset ---------------------------------------------------------------------------
def ruleset_body(t):
    return {
        "name": t["name"], "target": "tag", "enforcement": "active",
        "conditions": {"ref_name": {"include": t["patterns"], "exclude": []}},
        "rules": [{"type": r} for r in t["rules"]],
        "bypass_actors": [{"actor_id": t["bypass_actor_id"], "actor_type": "RepositoryRole",
                           "bypass_mode": t["bypass_mode"]}],
    }


def area_tag_ruleset(c):
    t = c.s.get("tag_ruleset") or {}
    found = next((r for r in c.get("rulesets") or [] if r.get("name") == t["name"]
                  and r.get("target") == "tag"), None)
    if found is None:
        r = c.row(f"ruleset '{t['name']}'", "present", "absent")
        c.do("create tag ruleset " + t["name"], [r],
             lambda: c.write("POST", "rulesets", ruleset_body(t)))
        return
    cur = c.get(f"rulesets/{found['id']}") or {}
    rows = [
        c.row("enforcement", "active", cur.get("enforcement")),
        c.row("patterns", sorted(t["patterns"]),
              sorted(((cur.get("conditions") or {}).get("ref_name") or {}).get("include") or [])),
        c.row("rules", sorted(t["rules"]), sorted(x["type"] for x in cur.get("rules") or [])),
        c.row("bypass", [(t["bypass_actor_id"], "RepositoryRole", t["bypass_mode"])],
              sorted((b.get("actor_id"), b.get("actor_type"), b.get("bypass_mode"))
                     for b in cur.get("bypass_actors") or [])),
    ]
    bad = stale(rows)
    if bad:
        c.do("update tag ruleset " + t["name"], bad,
             lambda: c.write("PUT", f"rulesets/{found['id']}", ruleset_body(t)))


# --- environments --------------------------------------------------------------------------
def admin_ids(c):
    raw = c.sops.get("GITHUB_ADMIN_LOGINS")
    logins = [x.strip() for x in str(raw if raw is not None else "").split(",") if x.strip()]
    if not logins:
        logins = [c.repo.split("/")[0]]
    ids = []
    for login in dict.fromkeys(logins):
        rc, out, err = c.gh(["api", f"users/{login}", "-q", ".id"])
        if rc != 0 or not out.strip().isdigit():
            raise Fail("environments", f"resolve admin login ({len(logins)} admins): {err}")
        ids.append(int(out.strip()))
    return ids


def env_state(env):
    """(reviewer id set, prevent_self_review, wait_timer) from an environment's GET."""
    ids, prevent, wait = set(), False, None
    for rule in (env or {}).get("protection_rules") or []:
        if rule.get("type") == "required_reviewers":
            ids = {(x.get("type"), (x.get("reviewer") or {}).get("id"))
                   for x in rule.get("reviewers") or []}
            prevent = bool(rule.get("prevent_self_review"))
        elif rule.get("type") == "wait_timer":
            wait = rule.get("wait_timer")
    return ids, prevent, wait


def policy_set(c, name):
    data = c.get(f"environments/{name}/deployment-branch-policies") or {}
    return {(p["name"], p.get("type", "branch")): p["id"] for p in data.get("branch_policies") or []}


def area_environments(c):
    envs = c.s.get("environments") or {}
    admins = None
    for name, want in envs.items():
        cur = c.get(f"environments/{name}")
        wants_admins = want.get("reviewers") == "admins"
        if wants_admins and admins is None:
            admins = admin_ids(c)
        want_rev = {("User", i) for i in admins} if wants_admins else set()
        prevent_want = bool(want.get("prevent_self_review", False))
        c.area = f"environments:{name}"
        if cur is None:
            r = c.row("environment", "present", "absent")
            rows = [r]
        else:
            have_rev, prevent_have, wait = env_state(cur)
            dbp = cur.get("deployment_branch_policy") or {}
            rows = [
                c.row("reviewers", f"{len(want_rev)} admins" if wants_admins else "none",
                      f"{len(have_rev)} reviewers", "OK" if want_rev == have_rev
                      else "OUT OF DATE"),
                c.row("prevent_self_review", prevent_want, prevent_have),
                c.row("deployment_branch_policy", "custom policies only",
                      "custom policies only" if dbp.get("custom_branch_policies")
                      and not dbp.get("protected_branches") else "other",
                      ),
            ]
        bad = stale(rows)
        if bad:
            body = {
                "reviewers": [{"type": t, "id": i} for t, i in sorted(want_rev)],
                "prevent_self_review": prevent_want,
                "deployment_branch_policy": {"protected_branches": False,
                                             "custom_branch_policies": True},
            }
            if cur and cur.get("can_admins_bypass") is not None:
                body["can_admins_bypass"] = cur["can_admins_bypass"]
            if cur and env_state(cur)[2] is not None:
                body["wait_timer"] = env_state(cur)[2]
            c.do(f"configure environment {name}", bad,
                 lambda: c.write("PUT", f"environments/{name}", body))
            if cur is None and c.apply:
                c.created_env = True
        # branch/tag policies
        wanted = {(b, "branch") for b in want.get("branches") or []} | {
            (t, "tag") for t in want.get("tags") or []}
        have = policy_set(c, name) if (cur is not None or c.apply) else {}
        for key in sorted(wanted):
            c.row(f"{key[1]} policy {key[0]}", "present",
                  "present" if key in have else "missing")
            if key not in have:
                r = c.rows[-1]
                c.do(f"allow {key[1]} {key[0]} on {name}", [r], lambda k=key: c.write(
                    "POST", f"environments/{name}/deployment-branch-policies",
                    {"name": k[0], "type": k[1]}))
        for key in sorted(set(have) - wanted):
            r = c.row(f"{key[1]} policy {key[0]}", "absent", "present")
            c.do(f"remove {key[1]} {key[0]} from {name}", [r], lambda k=key: c.write(
                "DELETE", f"environments/{name}/deployment-branch-policies/{have[k]}"))
    c.area = "environments"


# --- workflows -----------------------------------------------------------------------------
def gate_problems(c, w):
    env = w.get("gate_environment", "maintenance")
    problems = []
    if c.get(f"environments/{env}") is None:
        return [f"environment {env} does not exist"]
    if set(policy_set(c, env)) != {("main", "branch")}:
        problems.append(f"environment {env} lacks its main-only deployment policy")
    need = sorted(n for n, e in (c.inv or {}).items()
                  if e.get("kind") == "secret" and env in (e.get("scopes") or [])
                  and e.get("required", True))
    have = c.secret_names(env)
    missing = [n for n in need if n not in have]
    if missing:
        problems.append(f"{env} secrets missing: {', '.join(missing)}")
    repo_have = c.secret_names()
    missing = [n for n in w.get("gate_repo_secrets") or [] if n not in repo_have]
    if missing:
        problems.append(f"repository secrets missing: {', '.join(missing)}")
    return problems


def area_workflows(c):
    w = c.s.get("workflows") or {}
    problems = None
    for name in w.get("enable") or []:
        cur = c.get(f"actions/workflows/{name}.yml")
        if cur is None:
            c.row(name, "active", "workflow file not found", "BLOCKED")
            continue
        if cur.get("state") == "active":
            c.row(name, "active", "active")
            continue
        if problems is None:
            problems = gate_problems(c, w)
        if problems:
            c.row(name, "active", f"{cur.get('state')}; " + "; ".join(problems), "BLOCKED")
            continue
        r = c.row(name, "active", cur.get("state"))

        def enable(n=name):
            rc, out, err = c.gh(["workflow", "enable", f"{n}.yml", "-R", c.repo])
            if rc != 0:
                raise Fail("workflows", f"gh workflow enable {n}: {err}")
        c.do(f"enable workflow {name}", [r], enable)


RUNNERS = {
    "repo": area_repo, "actions": area_actions, "branch": area_branch,
    "tag-ruleset": area_tag_ruleset, "environments": area_environments,
    "workflows": area_workflows,
}


def print_rows(rows):
    for area, setting, status, detail in rows:
        print(f"{area:<24} {setting:<36} {status:<12} {detail}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", required=True)
    ap.add_argument("--settings", required=True)
    ap.add_argument("--inventory", required=True)
    ap.add_argument("--apply", action="store_true")
    ap.add_argument("--only", default="")
    a = ap.parse_args()
    only = [x for x in a.only.split(",") if x]
    for x in only:
        if x not in AREAS:
            print(f"unknown area '{x}' (areas: {', '.join(AREAS)})", file=sys.stderr)
            return 2
    with open(a.settings) as f:
        settings = yaml.safe_load(f) or {}
    with open(a.inventory) as f:
        inventory = yaml.safe_load(f) or {}
    try:
        sops = json.load(sys.stdin) or {}
    except ValueError:
        sops = {}
    c = Ctx(a.repo, settings, inventory, sops, a.apply)
    todo = [x for x in AREAS if not only or x in only]
    print(f"{a.repo}: {'apply' if a.apply else 'report'}: {', '.join(todo)}")
    allrows = []
    try:
        for area in todo:
            c.area = area
            c.rows = []
            RUNNERS[area](c)
            print_rows(c.rows)
            allrows += c.rows
    except Fail as e:
        print_rows(c.rows)
        print(f"ERROR [{e.area}]: {e.msg}", file=sys.stderr)
        return 1
    if c.created_env:
        print("next: scripts/gh-secrets-sync.sh --apply   (fills the new environment's secrets)")
    bad = [r for r in allrows if r[2] in ("OUT OF DATE", "BLOCKED")]
    if bad:
        print(f"{len(bad)} setting(s) out of date or blocked" + ("" if a.apply else
              "; run with --apply to change them"))
        return 1
    print("all settings up to date" if not a.apply else "done")
    return 0


if __name__ == "__main__":
    sys.exit(main())
