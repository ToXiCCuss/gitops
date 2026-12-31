#!/usr/bin/env bash
# The PostgreSQL of dev is provisioned like the one of prod: the manifests kube-postgresql-dev*.yaml are the same as
# kube-postgresql*.yaml except for the differences listed here. Needs python with PyYAML. Usage: dev-manifests-test.sh
set -euo pipefail

REPOSITORY_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
readonly REPOSITORY_ROOT

main() {
  command -v python >/dev/null || { echo "python is missing" >&2; exit 1; }
  cd "$REPOSITORY_ROOT/kubernetes/databases/kubectl"
  python -I - <<'PYTHON'
import re
import sys
from pathlib import Path

import yaml

SUFFIXES = ["", "-metrics", "-network-policy"]
CLIENTS = ["dev", "netbird"]
CLIENT_PACKAGE = re.compile(r"postgresql(\d+)-client")
failures = 0


def check(description, passed, detail=""):
    global failures
    failures += not passed
    print(f"{'ok' if passed else 'FAILED'}: {description}" + ("" if passed else f"\n  {detail}"), file=sys.stderr)


def load(name):
    path = Path(name)
    return [o for o in yaml.safe_load_all(path.read_text(encoding="utf-8")) if o] if path.exists() else []


def differences(path, prod, dev):
    if isinstance(prod, dict) and isinstance(dev, dict):
        return [d for key in sorted({*prod, *dev}) for d in differences(f"{path}.{key}", prod.get(key), dev.get(key))]
    if isinstance(prod, list) and isinstance(dev, list) and len(prod) == len(dev):
        return [d for index, pair in enumerate(zip(prod, dev)) for d in differences(f"{path}[{index}]", *pair)]
    return [] if prod == dev else [f"{path}: {prod!r} / {dev!r}"]


# What prod would look like as dev. The image is free: dev gets a new version first
def expected(item, dev):
    item["metadata"]["namespace"] = "postgresql-dev"
    if item["kind"] == "Cluster":
        item["spec"]["imageName"] = dev["spec"]["imageName"]
    if item["kind"] == "NetworkPolicy":
        rule = next(r for r in item["spec"]["ingress"] if {"protocol": "TCP", "port": 5432} in r.get("ports", []))
        rule["from"][0]["namespaceSelector"]["matchExpressions"][0]["values"] = CLIENTS
    return item


def major_of_image(name):
    return int(re.search(r":(\d+)", load(name)[0]["spec"]["imageName"]).group(1))


for suffix in SUFFIXES:
    prod, dev = load(f"kube-postgresql{suffix}.yaml"), load(f"kube-postgresql-dev{suffix}.yaml")
    check(f"dev{suffix}: has the same objects", prod and len(prod) == len(dev), f"{len(prod)} / {len(dev)}")
    for prod_item, dev_item in zip(prod, dev):
        found = differences(prod_item["kind"], expected(prod_item, dev_item), dev_item)
        check(f"dev{suffix}: {prod_item['kind']} is the one of prod", not found, "\n  ".join(found))

# The Developer Portal chooses the file of its pull requests by the name of the database
names = load("../../../databases/postgresql-dev.yaml")[0]["databases"]
check("every database of dev ends with _dev", all(name.endswith("_dev") for name in names), str(list(names)))

# pg_dump refuses a server that is newer than itself
for server in ["postgresql", "postgresql-dev"]:
    if not Path(f"kube-{server}.yaml").exists():
        continue
    for job in ["apply", "backup", "restore"]:
        path = Path(f"kube-{server}-{job}.yaml")
        if path.exists():
            clients = [int(version) for version in CLIENT_PACKAGE.findall(path.read_text(encoding="utf-8"))]
            check(f"{path.name}: the client is not older than the server", clients and min(clients) >= major_of_image(f"kube-{server}.yaml"), str(clients))

if failures:
    sys.exit(f"{failures} checks failed")
print("all checks passed", file=sys.stderr)
PYTHON
}

main "$@"
