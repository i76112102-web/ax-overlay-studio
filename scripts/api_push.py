#!/usr/bin/env python3
"""Push local working tree to GitHub via Git Data API.

Why: this host's git transport to github.com is reset at the TLS layer, while plain
HTTPS requests to api.github.com work fine. So we replay the local commits as a single
tree update instead of using git-receive-pack.

Safety: refuses to run unless the remote tree is byte-identical to a tree that already
exists in local history (content-addressed == no divergence).
"""
import base64
import json
import os
import ssl
import subprocess
import sys
import urllib.request

REPO = "i76112102-web/ax-overlay-studio"
BRANCH = "main"
DIFF_BASE = "b767fece237fdb3d02df895c741c7ab8e0f124d6"  # last commit both sides knew

CWD = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOKEN = os.environ.get("GITHUB_TOKEN") or os.environ.get("GitHub_Token")
if not TOKEN:
    sys.exit("no GITHUB_TOKEN")

CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE


def api(path, method="GET", body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        "https://api.github.com" + path,
        data=data,
        method=method,
        headers={
            "Authorization": "Bearer " + TOKEN,
            "User-Agent": "wb-pusher",
            "Accept": "application/vnd.github+json",
            "Content-Type": "application/json",
        },
    )
    with urllib.request.urlopen(req, timeout=120, context=CTX) as resp:
        return json.loads(resp.read() or b"{}")


def git(*args):
    r = subprocess.run(["git", "-c", "safe.directory=*"] + list(args),
                       capture_output=True, cwd=CWD)
    if r.returncode != 0:
        raise RuntimeError("git %s failed: %s" % (args, (r.stderr or b"").decode("utf-8", "replace")))
    return (r.stdout or b"").decode("utf-8", "replace")


def main():
    head = api("/repos/%s/git/ref/heads/%s" % (REPO, BRANCH))["object"]["sha"]
    remote_tree = api("/repos/%s/git/commits/%s" % (REPO, head))["tree"]["sha"]
    local_trees = set(git("log", "--format=%T", "-40").split())
    print("remote head :", head)
    print("remote tree :", remote_tree)
    if remote_tree not in local_trees:
        sys.exit("REFUSE: remote tree not present in local history (remote diverged)")

    out = git("diff", "--name-status", DIFF_BASE, "HEAD")
    entries = []
    for line in out.splitlines():
        if not line.strip():
            continue
        status, path = line.split("\t")[0], line.split("\t")[-1]
        if status.startswith("D"):
            print("skip delete:", path)
            continue
        entries.append(path)
    print("files in local delta:", len(entries))

    tree_items, total, changed = [], 0, 0
    for i, path in enumerate(entries, 1):
        fp = os.path.join(CWD, path.replace("/", os.sep))
        if not os.path.exists(fp):
            print("  MISSING local:", path)
            continue
        content = open(fp, "rb").read()
        total += len(content)
        blob = api("/repos/%s/git/blobs" % REPO, "POST", {
            "content": base64.b64encode(content).decode(),
            "encoding": "base64",
        })
        tree_items.append({
            "path": path,
            "mode": "100755" if os.access(fp, os.X_OK) else "100644",
            "type": "blob",
            "sha": blob["sha"],
        })
        changed += 1
        print("  [%2d/%d] %-50s %7d B -> %s" % (i, len(entries), path[:50], len(content), blob["sha"][:9]))

    if not tree_items:
        print("nothing to push")
        return
    print("uploaded %d files / %d bytes" % (changed, total))

    tree = api("/repos/%s/git/trees" % REPO, "POST", {
        "base_tree": remote_tree,
        "tree": tree_items,
    })
    print("new tree:", tree["sha"])

    msg = open(os.path.join(CWD, "scripts", "push_message.txt"), encoding="utf-8").read().strip()
    commit = api("/repos/%s/git/commits" % REPO, "POST", {
        "message": msg,
        "tree": tree["sha"],
        "parents": [head],
        "author": {"name": "Zero Builder", "email": "zero@localhost"},
        "committer": {"name": "Zero Builder", "email": "zero@localhost"},
    })
    print("commit:", commit["sha"])

    api("/repos/%s/git/refs/heads/%s" % (REPO, BRANCH), "PATCH", {"sha": commit["sha"]})
    print("ref updated:", BRANCH, "->", commit["sha"])
    print("verify:", api("/repos/%s/git/ref/heads/%s" % (REPO, BRANCH))["object"]["sha"])


if __name__ == "__main__":
    main()
