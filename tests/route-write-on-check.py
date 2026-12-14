"""The "on" half of the route-write off-switch checks: on.yaml must hold every document of off.yaml, unchanged,
plus exactly the route-write ClusterRole and binding (labels aside, which each chart renders its own way). Helm
orders documents by kind, so they are compared as a multiset.
Usage: route-write-on-check.py <off.yaml> <on.yaml>. Exit 0 when it holds; otherwise prints why."""
import re
import sys
from collections import Counter

ROLE = """apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: axera-integration-route-write-{ns}
rules:
  - apiGroups: ["route.openshift.io"]
    resources: ["routes"]
    verbs: ["patch"]
"""

BINDING = """apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: axera-integration-route-write-{ns}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: axera-integration-route-write-{ns}
subjects:
  - kind: ServiceAccount
    name: axera-integration-sa
    namespace: {ns}
"""


def docs(text):
    return [d.strip("\n") + "\n" for d in re.split(r"(?m)^---\s*$", text) if d.strip()]


def without_labels(text):
    out, skipping = [], False
    for line in text.splitlines():
        if line.startswith("# Source:"):
            continue
        if line == "  labels:":
            skipping = True
            continue
        if skipping and line.startswith("    "):
            continue
        skipping = False
        out.append(line)
    return "\n".join(out) + "\n"


def main(off_path, on_path):
    off = open(off_path, encoding="utf-8").read()
    on = open(on_path, encoding="utf-8").read()
    binding = re.search(r"(?m)^  name: axera-integration-binding-(\S+)$", off)
    if binding is None:
        print("  the off render has no axera-integration-binding-<namespace>")
        return 1
    added = Counter(docs(on)) - Counter(docs(off))
    missing = Counter(docs(off)) - Counter(docs(on))
    if missing:
        print(f"  on drops or changes {sum(missing.values())} document(s) of the off render")
        return 1
    ns = binding.group(1)
    got = sorted(without_labels(d) for d in added.elements())
    want = sorted([ROLE.format(ns=ns), BINDING.format(ns=ns)])
    if got != want:
        print("  the documents on adds are not the route-write role and binding:")
        for d in got:
            print("".join("    " + l + "\n" for l in d.splitlines()[:20]))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2]))
