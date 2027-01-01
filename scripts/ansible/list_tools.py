#!/usr/bin/env python3
"""Show every tool that Ansible installs on the nodes and the commands that roll Ansible out.

The tools come from the roles, so a new package shows up without a change here. Read-only.
Version and purpose come from dpkg and are only known on a node.

Usage: python3 scripts/ansible/list_tools.py
"""

import argparse
import re
import shutil
import subprocess
from pathlib import Path
from typing import Any, Iterator, NamedTuple

import yaml

ANSIBLE_DIR = Path(__file__).resolve().parents[2] / "ansible"
APT_MODULES = ("apt", "ansible.builtin.apt")
BLOCK_KEYS = ("block", "rescue", "always")
VARIABLE_PATTERN = re.compile(r"\{\{\s*(\w+)\s*\}\}")
DPKG_FORMAT = "${db:Status-Status}\t${Version}\t${binary:Summary}"
DPKG_INSTALLED = "installed"
UNKNOWN = "-"
NOT_INSTALLED = "not installed"
HEADER = ("TOOL", "ROLE", "VERSION", "PURPOSE")

# k3s is the only tool that does not come from apt: the role runs the official install script
K3S_ROLE = "k3s"
K3S_VERSION_VARIABLE = "k3s_version"
K3S_PURPOSE = "Kubernetes (version pinned in Git)"

ROLLOUT_COMMANDS = (
    ("Update the checkout", "git pull"),
    ("Dry run", "ansible-playbook -i inventory.ini site.yml --check --diff"),
    ("Apply", "ansible-playbook -i inventory.ini site.yml"),
    ("Apply one role", "ansible-playbook -i inventory.ini site.yml --tags <firewall|k3s|node_exporter|wireguard>"),
)


class Tool(NamedTuple):
    name: str
    roles: str
    version: str
    purpose: str


def load_yaml(path: Path) -> Any:
    content = path.read_text(encoding="utf-8")
    return yaml.safe_load(content)


def load_role_defaults(role_dir: Path) -> dict[str, Any]:
    defaults_file = role_dir / "defaults" / "main.yml"
    return load_yaml(defaults_file) if defaults_file.exists() else {}


def iterate_tasks(tasks: list[dict[str, Any]]) -> Iterator[dict[str, Any]]:
    for task in tasks:
        yield task
        for key in BLOCK_KEYS:
            nested_tasks = task.get(key, [])
            yield from iterate_tasks(nested_tasks)


def resolve_variables(text: str, defaults: dict[str, Any]) -> str:
    return VARIABLE_PATTERN.sub(lambda match: str(defaults[match.group(1)]), text)


def packages_of_task(task: dict[str, Any], defaults: dict[str, Any]) -> list[str]:
    options = next((task[module] for module in APT_MODULES if module in task), {})
    names = options.get("name", []) if options.get("state") != "absent" else []
    name_list = [names] if isinstance(names, str) else names
    return [resolve_variables(name, defaults) for name in name_list]


def packages_of_role(role_dir: Path) -> Iterator[str]:
    defaults = load_role_defaults(role_dir)
    task_files = sorted(role_dir.glob("tasks/*.yml"))
    for task_file in task_files:
        tasks = load_yaml(task_file)
        for task in iterate_tasks(tasks):
            yield from packages_of_task(task, defaults)


def collect_roles_by_package() -> dict[str, list[str]]:
    roles_by_package: dict[str, list[str]] = {}
    role_dirs = sorted(ANSIBLE_DIR.glob("roles/*"))
    for role_dir in role_dirs:
        for package in packages_of_role(role_dir):
            roles = roles_by_package.setdefault(package, [])
            if role_dir.name not in roles:
                roles.append(role_dir.name)
    return roles_by_package


def describe_package(package: str) -> tuple[str, str]:
    """Return the installed version and the purpose of a package."""
    version, purpose = UNKNOWN, UNKNOWN
    if shutil.which("dpkg-query"):
        command = ["dpkg-query", "--show", f"--showformat={DPKG_FORMAT}", package]
        result = subprocess.run(command, capture_output=True, text=True, check=False)
        status, _, details = result.stdout.partition("\t")
        version = NOT_INSTALLED
        if status == DPKG_INSTALLED:
            version, _, purpose = details.partition("\t")
    return version, purpose


def describe_k3s() -> Tool:
    defaults = load_role_defaults(ANSIBLE_DIR / "roles" / K3S_ROLE)
    return Tool(K3S_ROLE, K3S_ROLE, defaults[K3S_VERSION_VARIABLE], K3S_PURPOSE)


def collect_tools() -> list[Tool]:
    tools = [describe_k3s()]
    roles_by_package = collect_roles_by_package()
    for package, roles in roles_by_package.items():
        version, purpose = describe_package(package)
        role_names = ", ".join(roles)
        tool = Tool(package, role_names, version, purpose)
        tools.append(tool)
    return sorted(tools)


def print_table(rows: list[tuple[str, ...]]) -> None:
    columns = zip(*rows)
    widths = [max(map(len, column)) for column in columns]
    for row in rows:
        cells = [cell.ljust(width) for cell, width in zip(row, widths)]
        line = "  ".join(cells)
        print(line.rstrip())


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.parse_args()
    tools = collect_tools()
    print("Tools installed by Ansible\n")
    print_table([HEADER, *tools])
    print(f"\nRoll out (on the node, as root, in {ANSIBLE_DIR})\n")
    print_table(list(ROLLOUT_COMMANDS))


if __name__ == "__main__":
    main()
