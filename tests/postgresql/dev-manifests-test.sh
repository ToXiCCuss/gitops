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

SUFFIXES = ["", "-metrics", "-network-policy", "-apply", "-backup", "-restore"]
CLIENTS = ["dev", "netbird"]
CLIENT_PACKAGE = re.compile(r"postgresql(\d+)-client")
# At other times than prod, and the backup before the offsite sync at 5, 11, 17 and 23
SCHEDULES = {"postgresql-apply": "15,45 8-20 * * *", "postgresql-backup": "15 4,10,16,22 * * *", "postgresql-restore": "0 0 1 1 *"}
SETTINGS = {"PGHOST": "postgresql-rw.postgresql-dev.svc.cluster.local", "POSTGRESQL_SERVER": "postgresql-dev"}
REPOSITORY = "s3:http://rustfs.storage.svc.cluster.local:9000/databases/restic-dev"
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
    if item["kind"] == "ConfigMap" and item["metadata"]["name"] == "postgresql-apply":
        item["data"].update(SETTINGS)
    if item["kind"] == "CronJob":
        item["spec"]["schedule"] = SCHEDULES[item["metadata"]["name"]]
        container = item["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]
        for variable in container["env"]:
            if variable["name"] == "RESTIC_REPOSITORY":
                variable["value"] = REPOSITORY
        package = CLIENT_PACKAGE.search(yaml.safe_dump(dev, width=10**6))
        container["args"] = [CLIENT_PACKAGE.sub(package.group(0) if package else "missing", text) for text in container["args"]]
    return item


def major_of_image(name):
    return int(re.search(r":(\d+)", load(name)[0]["spec"]["imageName"]).group(1))


for suffix in SUFFIXES:
    # The login in Vault exists once, for the ServiceAccounts of both namespaces
    prod = [o for o in load(f"kube-postgresql{suffix}.yaml") if o["kind"] != "KubernetesAuthEngineRole"]
    dev = load(f"kube-postgresql-dev{suffix}.yaml")
    check(f"dev{suffix}: has the same objects", prod and len(prod) == len(dev), f"{len(prod)} / {len(dev)}")
    for prod_item, dev_item in zip(prod, dev):
        found = differences(prod_item["kind"], expected(prod_item, dev_item), dev_item)
        check(f"dev{suffix}: {prod_item['kind']} is the one of prod", not found, "\n  ".join(found))

role = next(o for o in load("kube-postgresql-apply.yaml") if o["kind"] == "KubernetesAuthEngineRole")
namespaces = role["spec"]["targetNamespaces"]["targetNamespaces"]
check("the jobs of both servers log in to Vault, nobody else", namespaces == ["postgresql", "postgresql-dev"], str(namespaces))
secrets = {o["metadata"]["namespace"]: o["stringData"] for o in load("../../secrets/postgresql-backup.yaml")}
check("both backups have the same Secret", secrets.get("postgresql") == secrets.get("postgresql-dev"), str(list(secrets)))

# The Developer Portal chooses the file of its pull requests by the name of the database
names = load("../../../databases/postgresql-dev.yaml")[0]["databases"]
check("every database of dev ends with _dev", all(name.endswith("_dev") for name in names), str(list(names)))

# pg_dump refuses a server that is newer than itself
for server in ["postgresql", "postgresql-dev"]:
    for job in ["apply", "backup", "restore"]:
        path = Path(f"kube-{server}-{job}.yaml")
        clients = [int(version) for version in CLIENT_PACKAGE.findall(path.read_text(encoding="utf-8"))] if path.exists() else []
        check(f"{path.name}: the client is not older than the server", clients and min(clients) >= major_of_image(f"kube-{server}.yaml"), str(clients))

if failures:
    sys.exit(f"{failures} checks failed")
print("all checks passed", file=sys.stderr)
PYTHON
}

main "$@"
