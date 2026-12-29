"""Keeps only healthy node addresses in the public A records of Hetzner Cloud DNS zones.

Runs as a single long-lived pod: the health streaks of the nodes live in memory, so the loop writes
nothing to the Kubernetes API (etcd) and nothing to DNS while the set of healthy nodes is unchanged.
"""

from __future__ import annotations

import http.client
import json
import logging
import os
import socket
import ssl
import threading
import time
import urllib.parse
import urllib.request
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Callable, Mapping

HETZNER_API_URL = "https://api.hetzner.cloud/v1"
RECORD_TYPE = "A"
HTTPS_PORT = 443
HTTP_OK = 200
HTTP_SERVICE_UNAVAILABLE = 503
REQUEST_TIMEOUT_SECONDS = 5
ACTION_POLL_SECONDS = 1
ACTION_TIMEOUT_SECONDS = 30
ACTION_RUNNING = "running"
ACTION_SUCCESS = "success"
METRICS_PORT = 9090
LIVENESS_PATH = "/healthz"
METRICS_PATH = "/metrics"
MISSED_LOOPS_BEFORE_UNHEALTHY = 3
# A run may wait for the API: a restart in the middle would only lose the health streaks
MIN_LOOP_AGE_LIMIT_SECONDS = 120
LIST_SEPARATOR = ","
ZONE_SEPARATOR = "/"
DEFAULT_FAILURES_TO_REMOVE = 2
DEFAULT_SUCCESSES_TO_RESTORE = 3
DEFAULT_INTERVAL_SECONDS = 30
DEFAULT_HEALTH_PATH = "/healthz"

LOG = logging.getLogger("dns-failover")


class DnsUpdateError(Exception):
    """A DNS change did not finish successfully."""


class ConfigurationError(Exception):
    """A required setting is missing or invalid."""


# Errors of one run that the next run may not have. A truncated answer is an HTTPException, not an OSError
RETRYABLE_ERRORS = (OSError, http.client.HTTPException, ValueError, KeyError, DnsUpdateError)


@dataclass(frozen=True)
class Thresholds:
    failures_to_remove: int
    successes_to_restore: int


@dataclass(frozen=True)
class Record:
    zone: str
    name: str

    @classmethod
    def parse(cls, value: str) -> Record:
        zone, _, name = value.partition(ZONE_SEPARATOR)
        if not zone or not name:
            raise ConfigurationError(f"record {value} is not <zone>/<name>")
        return cls(zone=zone, name=name)

    def __str__(self) -> str:
        return f"{self.name} in {self.zone}"


@dataclass(frozen=True)
class Settings:
    records: tuple[Record, ...]
    node_addresses: tuple[str, ...]
    health_host: str
    health_path: str
    interval_seconds: int
    thresholds: Thresholds
    token_file: Path

    @classmethod
    def from_environment(cls, environment: Mapping[str, str]) -> Settings:
        thresholds = Thresholds(
            failures_to_remove=optional_int(environment, "FAILURES_TO_REMOVE", DEFAULT_FAILURES_TO_REMOVE),
            successes_to_restore=optional_int(environment, "SUCCESSES_TO_RESTORE", DEFAULT_SUCCESSES_TO_RESTORE),
        )
        return cls(
            records=tuple(Record.parse(value) for value in required_list(environment, "RECORDS")),
            node_addresses=required_list(environment, "NODE_ADDRESSES"),
            health_host=required(environment, "HEALTH_HOST"),
            health_path=environment.get("HEALTH_PATH", DEFAULT_HEALTH_PATH),
            interval_seconds=optional_int(environment, "INTERVAL_SECONDS", DEFAULT_INTERVAL_SECONDS),
            thresholds=thresholds,
            token_file=required_path(environment, "TOKEN_FILE"),
        )


def required(environment: Mapping[str, str], key: str) -> str:
    raw = environment.get(key, "")
    value = raw.strip()
    if not value:
        raise ConfigurationError(f"environment variable {key} is required")
    return value


def required_list(environment: Mapping[str, str], key: str) -> tuple[str, ...]:
    value = required(environment, key)
    parts = (part.strip() for part in value.split(LIST_SEPARATOR))
    return tuple(part for part in parts if part)


def required_path(environment: Mapping[str, str], key: str) -> Path:
    value = required(environment, key)
    return Path(value)


def optional_int(environment: Mapping[str, str], key: str, default: int) -> int:
    value = environment.get(key, "")
    return int(value) if value.strip() else default


@dataclass(frozen=True)
class NodeHealth:
    """Health of one node with hysteresis: it changes only after a streak of equal check results."""

    is_healthy: bool
    failures: int = 0
    successes: int = 0

    def after_check(self, has_passed: bool, thresholds: Thresholds) -> NodeHealth:
        return self._after_pass(thresholds) if has_passed else self._after_failure(thresholds)

    def _after_pass(self, thresholds: Thresholds) -> NodeHealth:
        successes = self.successes + 1
        is_healthy = self.is_healthy or successes >= thresholds.successes_to_restore
        return NodeHealth(is_healthy=is_healthy, failures=0, successes=successes)

    def _after_failure(self, thresholds: Thresholds) -> NodeHealth:
        failures = self.failures + 1
        is_healthy = self.is_healthy and failures < thresholds.failures_to_remove
        return NodeHealth(is_healthy=is_healthy, failures=failures, successes=0)


def plan_records(
    current: tuple[str, ...], healthy: tuple[str, ...], managed: tuple[str, ...]
) -> tuple[str, ...]:
    """Returns the next record set.

    Safety rules: with no healthy node the records stay as they are; at most one managed address is removed per run; only managed addresses
    are added; addresses that are not managed stay untouched.
    """
    foreign = [address for address in current if address not in managed]
    removals = [address for address in current if address in managed and address not in healthy]
    postponed = removals[1:]
    managed_next = [address for address in managed if address in healthy or address in postponed]
    planned = tuple(foreign + managed_next)
    return planned if healthy else current


class PinnedHttpsConnection(http.client.HTTPSConnection):
    """Connects to a fixed address but sends SNI and Host of another name, like `curl --resolve`."""

    def __init__(self, address: str, host: str) -> None:
        self._tls_context = ssl.create_default_context()
        super().__init__(host, HTTPS_PORT, timeout=REQUEST_TIMEOUT_SECONDS, context=self._tls_context)
        self._address = address

    def connect(self) -> None:
        raw_socket = socket.create_connection((self._address, self.port), self.timeout)
        self.sock = self._tls_context.wrap_socket(raw_socket, server_hostname=self.host)


def is_node_serving(address: str, settings: Settings) -> bool:
    connection = PinnedHttpsConnection(address, settings.health_host)
    try:
        connection.request("GET", settings.health_path)
        response = connection.getresponse()
        is_serving = response.status == HTTP_OK
    except (OSError, http.client.HTTPException) as error:
        LOG.info("check of %s failed: %s", address, error)
        is_serving = False
    finally:
        connection.close()
    return is_serving


Opener = Callable[..., object]


class HetznerDns:
    """The few calls of the Hetzner Cloud DNS API this job needs (zone RRSets)."""

    def __init__(self, token: str, opener: Opener = urllib.request.urlopen) -> None:
        self._token = token
        self._opener = opener

    def record_addresses(self, record: Record) -> tuple[str, ...]:
        rrset_path = self._rrset_path(record)
        body = self._request("GET", rrset_path)
        records = body["rrset"]["records"]
        return tuple(entry["value"] for entry in records)

    def set_record_addresses(self, record: Record, addresses: tuple[str, ...]) -> None:
        rrset_path = self._rrset_path(record)
        payload = {"records": [{"value": address} for address in addresses]}
        body = self._request("POST", f"{rrset_path}/actions/set_records", payload)
        self._wait_for(body["action"])

    def _wait_for(self, action: dict) -> None:
        deadline = time.monotonic() + ACTION_TIMEOUT_SECONDS
        current = action
        while current["status"] == ACTION_RUNNING and time.monotonic() < deadline:
            time.sleep(ACTION_POLL_SECONDS)
            body = self._request("GET", f"/zones/actions/{current['id']}")
            current = body["action"]
        if current["status"] != ACTION_SUCCESS:
            raise DnsUpdateError(f"action {current['id']} ended with status {current['status']}")

    def _rrset_path(self, record: Record) -> str:
        zone = urllib.parse.quote(record.zone, safe="")
        record_name = urllib.parse.quote(record.name, safe="@*")
        return f"/zones/{zone}/rrsets/{record_name}/{RECORD_TYPE}"

    def _request(self, method: str, path: str, payload: dict | None = None) -> dict:
        data = None if payload is None else json.dumps(payload).encode()
        headers = {"Authorization": f"Bearer {self._token}", "Content-Type": "application/json"}
        request = urllib.request.Request(f"{HETZNER_API_URL}{path}", data=data, headers=headers, method=method)
        with self._opener(request, timeout=REQUEST_TIMEOUT_SECONDS) as response:
            raw = response.read()
        return json.loads(raw)


class Metrics:
    """Prometheus text metrics, written by the loop and read by the HTTP server thread."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._node_healthy: dict[str, int] = {}
        self._record_addresses: dict[Record, int] = {}
        self._removals = 0
        self._has_no_majority = 0
        self._last_success = 0.0
        self._last_loop = time.time()

    def set_node_healthy(self, address: str, is_healthy: bool) -> None:
        with self._lock:
            self._node_healthy[address] = int(is_healthy)

    def set_record_addresses(self, record: Record, count: int) -> None:
        with self._lock:
            self._record_addresses[record] = count

    def count_removals(self, count: int) -> None:
        with self._lock:
            self._removals += count

    def set_no_majority(self, has_no_majority: bool) -> None:
        with self._lock:
            self._has_no_majority = int(has_no_majority)

    def mark_loop(self, has_succeeded: bool) -> None:
        now = time.time()
        with self._lock:
            self._last_loop = now
            self._last_success = now if has_succeeded else self._last_success

    def seconds_since_loop(self) -> float:
        with self._lock:
            last_loop = self._last_loop
        return time.time() - last_loop

    def render(self) -> str:
        with self._lock:
            lines = [
                "# TYPE dns_failover_node_healthy gauge",
                *(f'dns_failover_node_healthy{{address="{a}"}} {v}' for a, v in self._node_healthy.items()),
                "# TYPE dns_failover_record_addresses gauge",
                *(
                    f'dns_failover_record_addresses{{zone="{r.zone}",name="{r.name}"}} {v}'
                    for r, v in self._record_addresses.items()
                ),
                "# TYPE dns_failover_removals_total counter",
                f"dns_failover_removals_total {self._removals}",
                "# TYPE dns_failover_no_majority gauge",
                f"dns_failover_no_majority {self._has_no_majority}",
                "# TYPE dns_failover_last_success_timestamp_seconds gauge",
                f"dns_failover_last_success_timestamp_seconds {self._last_success}",
            ]
        return "\n".join(lines) + "\n"


NodeCheck = Callable[[str], bool]


class Failover:
    def __init__(self, settings: Settings, dns: HetznerDns, check_node: NodeCheck, metrics: Metrics) -> None:
        self._settings = settings
        self._dns = dns
        self._check_node = check_node
        self._metrics = metrics
        self._health: dict[str, NodeHealth] = {}

    def start(self) -> None:
        """Takes the initial health from DNS, so a restart does not re-add a node that was removed."""
        reference = self._settings.records[0]
        present = self._dns.record_addresses(reference)
        self._health = {address: NodeHealth(is_healthy=address in present) for address in self._settings.node_addresses}

    def run_once(self) -> None:
        self._update_health()
        healthy = self._healthy_addresses()
        # When most checks fail, this pod is more likely cut off itself than most nodes are down
        has_majority = len(healthy) * 2 > len(self._settings.node_addresses)
        self._metrics.set_no_majority(not has_majority)
        if not has_majority:
            LOG.error("most nodes failed their check, records stay unchanged")
        targets = healthy if has_majority else ()
        failed = [record for record in self._settings.records if not self._try_sync(record, targets)]
        if failed:
            names = ", ".join(str(record) for record in failed)
            raise DnsUpdateError(f"not updated: {names}")

    def _try_sync(self, record: Record, healthy: tuple[str, ...]) -> bool:
        """A problem with one zone must not keep a dead address in the other."""
        try:
            self._sync_record(record, healthy)
            has_succeeded = True
        except RETRYABLE_ERRORS:
            LOG.exception("record %s failed", record)
            has_succeeded = False
        return has_succeeded

    def _update_health(self) -> None:
        for address in self._settings.node_addresses:
            has_passed = self._check_node(address)
            health = self._health[address].after_check(has_passed, self._settings.thresholds)
            self._health[address] = health
            self._metrics.set_node_healthy(address, health.is_healthy)

    def _healthy_addresses(self) -> tuple[str, ...]:
        return tuple(address for address, health in self._health.items() if health.is_healthy)

    def _sync_record(self, record: Record, healthy: tuple[str, ...]) -> None:
        current = self._dns.record_addresses(record)
        planned = plan_records(current, healthy, self._settings.node_addresses)
        if set(planned) != set(current):
            LOG.warning("record %s: %s -> %s", record, current, planned)
            self._dns.set_record_addresses(record, planned)
            removed = set(current) - set(planned)
            removed_count = len(removed)
            self._metrics.count_removals(removed_count)
        planned_count = len(planned)
        self._metrics.set_record_addresses(record, planned_count)


def run_forever(failover: Failover, metrics: Metrics, interval_seconds: int) -> None:
    failover.start()
    while True:
        try:
            failover.run_once()
            has_succeeded = True
        except RETRYABLE_ERRORS as error:
            LOG.exception("run failed, retrying in %s s: %s", interval_seconds, error)
            has_succeeded = False
        metrics.mark_loop(has_succeeded)
        time.sleep(interval_seconds)


def is_loop_alive(metrics: Metrics, interval_seconds: int) -> bool:
    max_loop_age = max(interval_seconds * MISSED_LOOPS_BEFORE_UNHEALTHY, MIN_LOOP_AGE_LIMIT_SECONDS)
    return metrics.seconds_since_loop() < max_loop_age


def serve_metrics(metrics: Metrics, interval_seconds: int) -> None:
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:  # noqa: N802 (name given by BaseHTTPRequestHandler)
            is_live = is_loop_alive(metrics, interval_seconds)
            status = HTTP_OK if self.path == METRICS_PATH or is_live else HTTP_SERVICE_UNAVAILABLE
            body = metrics.render() if self.path == METRICS_PATH else "ok\n"
            encoded = body.encode()
            content_length = len(encoded)
            self.send_response(status)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.send_header("Content-Length", f"{content_length}")
            self.end_headers()
            self.wfile.write(encoded)

        def log_message(self, format: str, *args: object) -> None:  # noqa: A002 (signature of the base class)
            """Probes and scrapes would flood the log."""

    server = ThreadingHTTPServer(("", METRICS_PORT), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    settings = Settings.from_environment(os.environ)
    token = settings.token_file.read_text(encoding="utf-8").strip()
    dns = HetznerDns(token)
    metrics = Metrics()
    failover = Failover(settings, dns, lambda address: is_node_serving(address, settings), metrics)
    serve_metrics(metrics, settings.interval_seconds)
    run_forever(failover, metrics, settings.interval_seconds)


if __name__ == "__main__":
    main()
