#!/usr/bin/env python3
"""Check relative links and #anchors in the repository's Markdown files.

Usage: python3 -I scripts/check-doc-links.py [--root DIR]

Reads every tracked *.md (git ls-files in DIR, default: the repository root; without git, every
*.md under DIR). For each inline link or reference definition it checks that a relative target
exists and, when the target is a Markdown file (or the same file), that the #anchor matches a
heading there. Anchors are GitHub-style slugs, including the -1, -2 suffixes of duplicate
headings. http(s), mailto and other scheme links are ignored, as are fenced code blocks and
inline code spans. Link text and targets that are ADR template placeholders are allowlisted.

Exit codes: 0 no broken link, 1 at least one, 2 bad usage.
Output: one `file:line: link -> reason` per problem.
"""

import os
import re
import subprocess
import sys

# Placeholders in the ADR template and its README; they name files that do not exist.
ALLOWED_TARGETS = {
    "docs/adr/0000-template.md": {"NNNN-title.md"},
    "docs/adr/README.md": {"NNNN-title.md"},
}

FENCE = re.compile(r"^(\s*)(`{3,}|~{3,})(.*)$")
LIST_ITEM = re.compile(r"^\s*(?:[-*+]|\d{1,9}[.)])\s")
HEADING = re.compile(r"^\s{0,3}(#{1,6})\s+(.*?)(?:\s+#+)?\s*$")
INLINE_LINK = re.compile(r"!?\[(?:[^\[\]]|\[[^\]]*\])*\]\(\s*(<[^>]*>|[^)\s]*)(?:\s+(?:\"[^\"]*\"|'[^']*'))?\s*\)")
REF_DEF = re.compile(r"^\s{0,3}\[[^\]]+\]:\s*(<[^>]*>|\S+)")
SCHEME = re.compile(r"^[A-Za-z][A-Za-z0-9+.-]*:")
CODE_SPAN = re.compile(r"(`+)(?:(?!\1).)+?\1")


def slugify(text):
    """GitHub's heading slug: strip markup, lowercase, drop punctuation, spaces to hyphens."""
    text = re.sub(r"!?\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"<[^>]+>", "", text)
    text = text.replace("`", "").lower()
    text = re.sub(r"[^\w\- ]", "", text)
    return text.replace(" ", "-")


def scan(path):
    """Return (anchors, links): the heading slugs and (lineno, target) pairs of one file."""
    anchors, seen, links = set(), {}, []
    fence = None  # the opening fence's marker, e.g. "````" or "~~~"
    in_list = False
    with open(path, encoding="utf-8") as fh:
        lines = fh.read().splitlines()
    for no, line in enumerate(lines, 1):
        if fence is None:
            if LIST_ITEM.match(line):
                in_list = True
            elif line.strip() and not line[0].isspace():
                in_list = False
        m = FENCE.match(line)
        if m:
            indent, marker, rest = len(m.group(1).expandtabs(4)), m.group(2), m.group(3)
            if fence is None:
                # Up to 3 spaces of indent, or any indent inside a list item. A backtick fence's
                # info string cannot contain a backtick (that is an inline code span).
                if (indent <= 3 or in_list) and not (marker[0] == "`" and "`" in rest):
                    fence = marker
                    continue
            elif marker[0] == fence[0] and len(marker) >= len(fence) and not rest.strip() \
                    and (indent <= 3 or in_list):
                fence = None
                continue
        if fence:
            continue
        h = HEADING.match(line)
        if h:
            slug = slugify(h.group(2))
            n = seen.get(slug, 0)
            seen[slug] = n + 1
            anchors.add(slug if n == 0 else "%s-%d" % (slug, n))
        stripped = CODE_SPAN.sub("", line)
        for lm in INLINE_LINK.finditer(stripped):
            links.append((no, lm.group(1)))
        rm = REF_DEF.match(stripped)
        if rm:
            links.append((no, rm.group(1)))
    return anchors, links


def markdown_files(root):
    try:
        out = subprocess.run(
            ["git", "-C", root, "ls-files", "*.md"], check=True, capture_output=True, text=True
        ).stdout
        files = [f for f in out.splitlines() if f]
    except (OSError, subprocess.CalledProcessError):
        files = []
        for base, dirs, names in os.walk(root):
            dirs[:] = [d for d in dirs if d != ".git"]
            files += [os.path.relpath(os.path.join(base, n), root) for n in names if n.endswith(".md")]
    return sorted(f for f in files if os.path.isfile(os.path.join(root, f)))


def main(argv):
    root = None
    args = argv[1:]
    if args in (["--help"], ["-h"]):
        print(__doc__)
        return 0
    if args ==["--root"] or args[:1] not in ([], ["--root"]):
        print(__doc__.split("\n\n")[0], file=sys.stderr)
        return 2
    if args:
        if len(args) != 2:
            print("usage: check-doc-links.py [--root DIR]", file=sys.stderr)
            return 2
        root = args[1]
    if root is None:
        root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
    root = os.path.abspath(root)

    cache = {}

    def info(rel):
        if rel not in cache:
            cache[rel] = scan(os.path.join(root, rel))
        return cache[rel]

    problems = []
    for rel in markdown_files(root):
        _, links = info(rel)
        for no, raw in links:
            target = raw[1:-1] if raw.startswith("<") and raw.endswith(">") else raw
            if not target or SCHEME.match(target):
                continue
            if target in ALLOWED_TARGETS.get(rel, ()):
                continue
            path, _, frag = target.partition("#")
            path = path.split("?", 1)[0]
            if path == "":
                dest = rel
            elif path.startswith("/"):
                dest = os.path.normpath(path.lstrip("/"))
            else:
                dest = os.path.normpath(os.path.join(os.path.dirname(rel), path))
            full = os.path.join(root, dest)
            if dest.startswith("..") or not os.path.exists(full):
                problems.append("%s:%d: %s -> missing file" % (rel, no, target))
                continue
            if frag and dest.endswith(".md") and os.path.isfile(full):
                if frag.lower() not in info(dest)[0]:
                    problems.append("%s:%d: %s -> missing anchor #%s in %s" % (rel, no, target, frag, dest))
    for p in problems:
        print(p)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
