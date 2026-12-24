#!/usr/bin/env python3
"""A minimal Kubernetes API server for render tests that need the chart's lookups (distribution detection,
the TC attach guard): helm install --dry-run=server against it reads what a fixture says the cluster holds.

    tests/fake-apiserver.py <fixture.json> <port-file> [<kinds-file>]

It listens on 127.0.0.1 on a free port (written to <port-file>) over plain HTTP and serves:
  /version, /api, /api/v1, /apis, /apis/<group>/<version>  discovery: the core resources the chart and Helm read,
                                                            apps/v1, and every group/version in fixture "apis";
  any path in fixture "objects"                             that object (a list path holds {"items": [...]});
  any other list path                                       an empty list (Helm's release history, for one);
  any other path                                            404 NotFound, which Helm's lookup reads as "none".
Writes are refused (405): a dry run never needs one. <kinds-file> holds "<apiVersion> <Kind>" lines, the kinds a
render of the chart creates: Helm maps every object of the release to a resource before a dry run, so each one
needs discovery. A fixture's "apis" are added on top, which is how a fixture serves a group the chart detects.

Fixture: {"apis": {"<group>/<version>": [["<resource>", "<Kind>", <namespaced>], ...]},
          "objects": {"/api/v1/nodes": {"items": [...]}, "/apis/apps/v1/namespaces/kube-system/daemonsets/x": {...}}}
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CORE = [
    ("nodes", "Node", False),
    ("namespaces", "Namespace", False),
    ("secrets", "Secret", True),
    ("configmaps", "ConfigMap", True),
    ("services", "Service", True),
    ("serviceaccounts", "ServiceAccount", True),
    ("pods", "Pod", True),
]
APPS = [("daemonsets", "DaemonSet", True), ("deployments", "Deployment", True)]
CLUSTER_SCOPED = {"ClusterRole", "ClusterRoleBinding", "Namespace", "CustomResourceDefinition",
                  "SecurityContextConstraints", "PriorityClass", "TracingPolicy", "Node"}


def resource_list(group_version, resources):
    return {
        "kind": "APIResourceList",
        "apiVersion": "v1",
        "groupVersion": group_version,
        "resources": [
            {"name": n, "singularName": "", "namespaced": ns, "kind": k, "verbs": ["get", "list", "watch"]}
            for n, k, ns in resources
        ],
    }


def main():
    fixture = json.load(open(sys.argv[1]))
    apis = {"apps/v1": list(APPS)}
    core = list(CORE)
    if len(sys.argv) > 3:
        for line in open(sys.argv[3]):
            if not line.strip():
                continue
            gv, kind = line.split()
            res = (kind.lower() + ("es" if kind.endswith("s") else "s"), kind, kind not in CLUSTER_SCOPED)
            target = core if gv == "v1" else apis.setdefault(gv, [])
            if all(r[1] != kind for r in target):
                target.append(res)
    for gv, res in fixture.get("apis", {}).items():
        apis[gv] = [tuple(r) for r in res]
    objects = fixture.get("objects", {})

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def send(self, code, body):
            data = json.dumps(body).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            path = self.path.split("?", 1)[0].rstrip("/")
            if path == "/version":
                return self.send(200, {"major": "1", "minor": "30", "gitVersion": "v1.30.0"})
            if path == "/api":
                return self.send(200, {"kind": "APIVersions", "versions": ["v1"]})
            if path == "/api/v1":
                return self.send(200, resource_list("v1", core))
            if path == "/apis":
                groups = {}
                for gv in apis:
                    g, v = gv.split("/")
                    groups.setdefault(g, []).append(v)
                return self.send(200, {
                    "kind": "APIGroupList",
                    "apiVersion": "v1",
                    "groups": [
                        {"name": g, "versions": [{"groupVersion": f"{g}/{v}", "version": v} for v in vs],
                         "preferredVersion": {"groupVersion": f"{g}/{vs[0]}", "version": vs[0]}}
                        for g, vs in groups.items()
                    ],
                })
            if path.startswith("/apis/") and path.count("/") == 3 and path[len("/apis/"):] in apis:
                gv = path[len("/apis/"):]
                return self.send(200, resource_list(gv, apis[gv]))
            if path in objects:
                body = dict(objects[path])
                if "items" in body:
                    body.setdefault("kind", "List")
                    body.setdefault("apiVersion", "v1")
                    body.setdefault("metadata", {})
                return self.send(200, body)
            rest = path.split("/")[3:] if path.startswith("/api/") else path.split("/")[4:]
            is_list = len(rest) == 3 if rest[:1] == ["namespaces"] and len(rest) >= 3 else len(rest) == 1
            if is_list:
                return self.send(200, {"kind": "List", "apiVersion": "v1", "metadata": {}, "items": []})
            return self.send(404, {"kind": "Status", "apiVersion": "v1", "status": "Failure",
                                   "reason": "NotFound", "code": 404, "message": f"{path} not found"})

        def refuse(self):
            self.send(405, {"kind": "Status", "apiVersion": "v1", "status": "Failure", "code": 405})

        do_POST = do_PUT = do_PATCH = do_DELETE = refuse

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    with open(sys.argv[2], "w") as f:
        f.write(str(server.server_address[1]))
    server.serve_forever()


if __name__ == "__main__":
    main()
