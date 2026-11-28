#!/usr/bin/env python3
"""Helper for secrets-fill-local.sh: fill github.sops.yaml fields from local sources (ADR 0015).

Reads the decrypted sops file as JSON on stdin (only to learn which fields are empty), resolves
each wanted field from its source and writes it with `sops set --value-stdin`. A value only ever
travels through pipes and stdin; it is never printed, never in argv, never on disk outside a
mktemp dir that is removed on exit. Run with `python3 -I`.

HCL (tfvars) is never parsed by hand: `tofu console` evaluates the variables and prints them
base64-encoded JSON, so escaping and HCL syntax are tofu's problem, not ours.
"""

import argparse
import base64
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

FIELDS = [
    "TOFU_STATE_BUCKET",
    "TOFU_ZONE_NAME",
    "TOFU_RECORD_NAME",
    "TOFU_ADMIN_USERS",
    "ANSIBLE_SITE_VARS",
    "AWS_TOFU_PLAN_ROLE_ARN",
    "AWS_TOFU_APPLY_ROLE_ARN",
    "PTT_FIREBASE_PROJECT_ID",
    "PTT_FIREBASE_APP_ID",
    "PTT_FIREBASE_API_KEY",
    "PTT_FIREBASE_SENDER_ID",
]
GRADLE_KEYS = {
    "PTT_FIREBASE_PROJECT_ID": "ptt.firebase.project-id",
    "PTT_FIREBASE_APP_ID": "ptt.firebase.app-id",
    "PTT_FIREBASE_API_KEY": "ptt.firebase.api-key",
    "PTT_FIREBASE_SENDER_ID": "ptt.firebase.sender-id",
}
ARN_OUTPUT = {
    "AWS_TOFU_PLAN_ROLE_ARN": "plan_role_arn",
    "AWS_TOFU_APPLY_ROLE_ARN": "apply_role_arn",
}
ARN_RE = re.compile(r"^arn:aws[a-z-]*:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]+$")
HCL_VARS = ("state_bucket_name", "zone_name", "record_name", "admin_users")

# A temp root module that only declares the variables, so no backend or provider is involved.
VARS_TF = "".join(f'variable "{v}" {{\n  type    = any\n  default = null\n}}\n' for v in HCL_VARS)
CONSOLE_EXPR = "base64encode(jsonencode({%s}))" % ", ".join(f"{v} = var.{v}" for v in HCL_VARS)


class Missing(Exception):
    """A source file or key does not exist; the message is the path to report."""


class Fail(Exception):
    """A source exists but is unusable; the message must not contain values."""


def is_empty(value):
    return value is None or (isinstance(value, str) and value.strip() == "")


def tofu_env(data_dir):
    """The environment minus everything that could redirect or reconfigure tofu."""
    drop = ("TF_VAR_", "TF_CLI_ARGS")
    gone = {"TF_WORKSPACE", "TF_ENCRYPTION", "TF_CLI_CONFIG_FILE"}
    env = {k: v for k, v in os.environ.items() if k not in gone and not k.startswith(drop)}
    env.update({"TF_DATA_DIR": str(data_dir), "TF_INPUT": "0", "TF_IN_AUTOMATION": "1"})
    return env


def run_tofu(args, cwd, env, stdin=None):
    """Run tofu with output captured. stderr is withheld unless PTT_FILL_DEBUG is set."""
    try:
        p = subprocess.run(["tofu", *args], cwd=cwd, env=env, input=stdin,
                           capture_output=True, text=True, check=False)
    except OSError as e:
        raise Fail(f"cannot run tofu ({e.strerror})") from None
    if p.returncode != 0 and os.environ.get("PTT_FILL_DEBUG"):
        sys.stderr.write(p.stderr)  # may quote tfvars source lines, values included
    return p


class Sources:
    def __init__(self, a, tmp):
        self.a = a
        self.tmp = Path(tmp)
        self.tfvars_cache = {}
        self.output_cache = {}
        self.outputs_error = None
        self.fb_cache = None
        self.ansible_checked = False

    # ---- tfvars -------------------------------------------------------------------------
    def tfvars(self, path):
        path = Path(path)
        if path in self.tfvars_cache:
            return self.tfvars_cache[path]
        if not path.is_file():
            raise Missing(self.a.shorten(path))
        mod = self.tmp / "hcl"
        mod.mkdir(exist_ok=True)
        (mod / "vars.tf").write_text(VARS_TF)
        p = run_tofu(["console", "-no-color", f"-var-file={path}"], mod,
                     tofu_env(self.tmp / "hcl-data"), stdin=CONSOLE_EXPR + "\n")
        if p.returncode != 0:
            raise Fail(f"tofu could not evaluate {self.a.shorten(path)} (exit {p.returncode}; "
                       "rerun with PTT_FILL_DEBUG=1 to see tofu's message)")
        try:
            quoted = json.loads(p.stdout.strip().splitlines()[-1])
            vals = json.loads(base64.b64decode(quoted))
        except (ValueError, IndexError):
            raise Fail(f"unexpected tofu console output for {self.a.shorten(path)}") from None
        self.tfvars_cache[path] = vals
        return vals

    def tfvar(self, path, name):
        v = self.tfvars(path).get(name)
        if is_empty(v):
            raise Missing(f"{self.a.shorten(path)} ({name} not set)")
        return v

    def string_var(self, path, name):
        v = self.tfvar(path, name)
        if not isinstance(v, str):
            raise Fail(f"{name} in {self.a.shorten(path)} is not a string")
        return v

    def prod_var(self, name):
        """zone_name / record_name from prod, and an error when bootstrap's copy differs."""
        v = self.string_var(self.a.prod_tfvars, name)
        if Path(self.a.bootstrap_tfvars).is_file():
            b = self.tfvars(self.a.bootstrap_tfvars).get(name)
            if not is_empty(b) and b != v:
                raise Fail(f"{name} differs between {self.a.shorten(self.a.bootstrap_tfvars)} "
                           f"and {self.a.shorten(self.a.prod_tfvars)}; fix the tfvars")
        return v

    def admin_users(self):
        v = self.tfvar(self.a.prod_tfvars, "admin_users")
        ok = (isinstance(v, list) and v and all(
            isinstance(u, dict) and isinstance(u.get("name"), str)
            and isinstance(u.get("ssh_public_keys"), list) for u in v))
        if not ok:
            raise Fail(f"admin_users in {self.a.shorten(self.a.prod_tfvars)} is not a non-empty "
                       "list of {name, ssh_public_keys}")
        return json.dumps(v, separators=(",", ":"), sort_keys=True)

    # ---- the rest -----------------------------------------------------------------------
    def site_vars(self):
        path = Path(self.a.site_vars)
        if not path.is_file():
            raise Missing(self.a.shorten(path))
        try:
            return path.read_bytes().decode("utf-8")
        except UnicodeDecodeError:
            raise Fail(f"{self.a.shorten(path)} is not valid UTF-8") from None

    def arn(self, field):
        if self.outputs_error is None and not self.output_cache:
            try:
                self.load_outputs()
            except Fail as e:
                self.outputs_error = e  # init is tried once per run, success or failure
        if self.outputs_error is not None:
            raise self.outputs_error
        v = self.output_cache.get(field)
        if v is None or not ARN_RE.match(v):
            raise Fail(f"tofu output {ARN_OUTPUT[field]} is not an IAM role ARN")
        return v

    def load_outputs(self):
        backend = Path(self.a.backend_hcl)
        if not backend.is_file():
            raise Missing(self.a.shorten(backend))
        env = tofu_env(self.tmp / "bootstrap-data")  # never the admin's own .terraform dir
        mod = self.copy_bootstrap()
        p = run_tofu([f"-chdir={mod}", "init", "-input=false", "-no-color",
                      "-lock=false", "-lockfile=readonly", f"-backend-config={backend}"], None, env)
        if p.returncode != 0:
            raise Fail(f"tofu init of bootstrap failed (exit {p.returncode}; rerun with "
                       "PTT_FILL_DEBUG=1 to see tofu's message)")
        for field, out in ARN_OUTPUT.items():
            p = run_tofu([f"-chdir={mod}", "output", "-no-color", "-raw", out], None, env)
            if p.returncode != 0:
                raise Fail(f"tofu output {out} failed (exit {p.returncode}; rerun with "
                           "PTT_FILL_DEBUG=1 to see tofu's message)")
            self.output_cache[field] = p.stdout.strip()

    def copy_bootstrap(self):
        """Copy the module's *.tf (not overrides) and lock file: no state, no .terraform, no
        override files can reach init/output."""
        src = Path(self.a.bootstrap_dir)
        dst = self.tmp / "bootstrap-mod"
        dst.mkdir(exist_ok=True)
        names = [f.name for f in src.glob("*.tf")
                 if f.is_file() and f.name != "override.tf" and not f.name.endswith("_override.tf")]
        if (src / ".terraform.lock.hcl").is_file():
            names.append(".terraform.lock.hcl")
        for n in names:
            shutil.copyfile(src / n, dst / n)
        if os.environ.get("PTT_FILL_DEBUG"):
            sys.stderr.write(f"debug: bootstrap module copied to {dst}: {sorted(names)}\n")
        return dst

    def firebase(self):
        if self.fb_cache is not None:
            return self.fb_cache
        if self.a.google_services:
            path = Path(self.a.google_services)
            if not path.is_file():
                raise Missing(self.a.shorten(path))
            try:
                d = json.loads(path.read_text())
                c = self.pick_client(d["client"])
                vals = {
                    "PTT_FIREBASE_PROJECT_ID": d["project_info"]["project_id"],
                    "PTT_FIREBASE_APP_ID": c["client_info"]["mobilesdk_app_id"],
                    "PTT_FIREBASE_API_KEY": c["api_key"][0]["current_key"],
                    "PTT_FIREBASE_SENDER_ID": d["project_info"]["project_number"],
                }
            except (ValueError, KeyError, IndexError, TypeError, AttributeError):
                raise Fail(f"{self.a.shorten(path)} is not a usable google-services.json") from None
            self.fb_cache = {k: str(v) for k, v in vals.items()}
        else:
            path = Path(self.a.gradle_properties)
            if not path.is_file():
                raise Missing(self.a.shorten(path))
            props = {}
            for line in path.read_text().splitlines():
                line = line.strip()
                if not line or line[0] in "#!":
                    continue
                m = re.match(r"([^=:\s]+)\s*[=:]\s*(.*)$", line)
                if m:
                    props[m.group(1)] = m.group(2).strip()
            self.fb_cache = {f: props.get(k, "") for f, k in GRADLE_KEYS.items()}
        return self.fb_cache

    def pick_client(self, clients):
        """The google-services.json client for the app: the only one, else --firebase-package."""
        def pkg(c):
            return c["client_info"]["android_client_info"]["package_name"]

        want = self.a.firebase_package
        if want:
            for c in clients:
                if pkg(c) == want:
                    return c
            names = ", ".join(sorted(pkg(c) for c in clients))
            raise Fail(f"no client with package {want} in google-services.json; found: {names}")
        if len(clients) == 1:
            return clients[0]
        names = ", ".join(sorted(pkg(c) for c in clients))
        raise Fail(f"google-services.json has several clients ({names}); "
                   "pass --firebase-package NAME")

    def firebase_field(self, field):
        v = self.firebase().get(field, "")
        if is_empty(v):
            where = self.a.google_services or self.a.gradle_properties
            key = "" if self.a.google_services else f" ({GRADLE_KEYS[field]} not set)"
            raise Missing(self.a.shorten(where) + key)
        return v

    def value(self, field):
        if field == "TOFU_STATE_BUCKET":
            return self.string_var(self.a.bootstrap_tfvars, "state_bucket_name")
        if field == "TOFU_ZONE_NAME":
            return self.prod_var("zone_name")
        if field == "TOFU_RECORD_NAME":
            return self.prod_var("record_name")
        if field == "TOFU_ADMIN_USERS":
            return self.admin_users()
        if field == "ANSIBLE_SITE_VARS":
            return self.site_vars()
        if field in ARN_OUTPUT:
            return self.arn(field)
        return self.firebase_field(field)


def sops_set(sops_file, field, value):
    p = subprocess.run(["sops", "set", "--value-stdin", sops_file, json.dumps([field])],
                       input=json.dumps(value), capture_output=True, text=True, check=False)
    if p.returncode != 0:
        raise Fail(f"sops set failed (exit {p.returncode})")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--sops-file", required=True)
    ap.add_argument("--home", default=os.path.expanduser("~"))
    ap.add_argument("--root", required=True)
    ap.add_argument("--bootstrap-tfvars", required=True)
    ap.add_argument("--prod-tfvars", required=True)
    ap.add_argument("--site-vars", required=True)
    ap.add_argument("--backend-hcl", required=True)
    ap.add_argument("--bootstrap-dir", required=True)
    ap.add_argument("--gradle-properties", required=True)
    ap.add_argument("--google-services", default="")
    ap.add_argument("--firebase-package", default="")
    ap.add_argument("--only", default="")
    ap.add_argument("--force", action="store_true")
    a = ap.parse_args()

    def shorten(p):
        s = str(p)
        for prefix, repl in ((a.root.rstrip("/") + "/", ""), (a.home.rstrip("/") + "/", "~/")):
            if s.startswith(prefix):
                return repl + s[len(prefix):]
        return s

    a.shorten = shorten

    wanted = [n for n in a.only.split(",") if n] if a.only else list(FIELDS)
    unknown = [n for n in wanted if n not in FIELDS]
    if unknown:
        print(f"unknown field(s): {', '.join(unknown)}; this script fills: {', '.join(FIELDS)}",
              file=sys.stderr)
        return 2

    try:
        current = json.load(sys.stdin)
    except ValueError:
        print("could not read the decrypted sops file", file=sys.stderr)
        return 1

    rc = 0
    tmp = tempfile.mkdtemp(prefix="ptt-fill-")
    try:
        src = Sources(a, tmp)
        for field in FIELDS:
            if field not in wanted:
                continue
            if field not in current:
                print(f"{field}: ERROR not a field of {shorten(a.sops_file)}")
                rc = 1
                continue
            if not a.force and not is_empty(current[field]):
                print(f"{field}: already set (skipped)")
                continue
            try:
                sops_set(a.sops_file, field, src.value(field))
                print(f"{field}: set")
            except Missing as e:
                print(f"{field}: source missing: {e}")
            except Fail as e:
                print(f"{field}: ERROR {e}")
                rc = 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return rc


if __name__ == "__main__":
    sys.exit(main())
