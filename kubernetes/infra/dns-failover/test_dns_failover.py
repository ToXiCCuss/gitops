import http.client
import io
import json
import unittest
from pathlib import Path
from unittest import mock

import dns_failover
from dns_failover import (
    ConfigurationError,
    DnsUpdateError,
    Failover,
    HetznerDns,
    Metrics,
    NodeHealth,
    Record,
    Settings,
    Thresholds,
    is_loop_alive,
    plan_records,
)

NODE_A = "198.51.100.1"
NODE_B = "198.51.100.2"
NODE_C = "198.51.100.3"
NODES = (NODE_A, NODE_B, NODE_C)
FOREIGN = "203.0.113.9"
THRESHOLDS = Thresholds(failures_to_remove=2, successes_to_restore=3)
APPS = Record(zone="example.org", name="*.cloud")
SITE = Record(zone="example.com", name="@")


class NodeHealthTest(unittest.TestCase):
    def test_stays_healthy_after_one_failure(self):
        health = NodeHealth(is_healthy=True).after_check(False, THRESHOLDS)
        self.assertTrue(health.is_healthy)

    def test_turns_unhealthy_after_two_failures_in_a_row(self):
        health = NodeHealth(is_healthy=True).after_check(False, THRESHOLDS).after_check(False, THRESHOLDS)
        self.assertFalse(health.is_healthy)

    def test_a_pass_resets_the_failure_streak(self):
        health = (
            NodeHealth(is_healthy=True)
            .after_check(False, THRESHOLDS)
            .after_check(True, THRESHOLDS)
            .after_check(False, THRESHOLDS)
        )
        self.assertTrue(health.is_healthy)

    def test_turns_healthy_only_after_three_passes_in_a_row(self):
        health = NodeHealth(is_healthy=False)
        states = []
        for _ in range(3):
            health = health.after_check(True, THRESHOLDS)
            states.append(health.is_healthy)
        self.assertEqual([False, False, True], states)


class PlanRecordsTest(unittest.TestCase):
    def test_keeps_records_when_all_nodes_are_healthy(self):
        self.assertEqual(NODES, plan_records(NODES, NODES, NODES))

    def test_removes_an_unhealthy_node(self):
        self.assertEqual((NODE_A, NODE_C), plan_records(NODES, (NODE_A, NODE_C), NODES))

    def test_removes_at_most_one_address_per_run(self):
        self.assertEqual((NODE_B, NODE_C), plan_records(NODES, (NODE_C,), NODES))

    def test_never_writes_an_empty_set(self):
        self.assertEqual(NODES, plan_records(NODES, (), NODES))

    def test_adds_a_recovered_node(self):
        self.assertEqual(NODES, plan_records((NODE_A, NODE_C), NODES, NODES))

    def test_adds_only_managed_addresses(self):
        self.assertEqual((NODE_A,), plan_records((NODE_A,), (NODE_A, FOREIGN), (NODE_A,)))

    def test_keeps_addresses_that_are_not_managed(self):
        self.assertEqual((FOREIGN, NODE_A), plan_records((FOREIGN, NODE_A, NODE_B), (NODE_A,), (NODE_A, NODE_B)))


class FakeDns:
    def __init__(self, records, addresses):
        self.records = {record: tuple(addresses) for record in records}
        self.writes = []
        self.broken_zone = None
        self.error = OSError("no answer")

    def record_addresses(self, record):
        if record.zone == self.broken_zone:
            raise self.error
        return self.records[record]

    def set_record_addresses(self, record, addresses):
        self.writes.append((record, addresses))
        self.records[record] = addresses


def settings_for(records):
    return Settings(
        records=records,
        node_addresses=NODES,
        health_host="node-health.example.org",
        health_path="/healthz",
        interval_seconds=30,
        thresholds=THRESHOLDS,
        token_file=Path("token"),
    )


class FailoverTest(unittest.TestCase):
    def setUp(self):
        self.records = (APPS, SITE)
        self.dns = FakeDns(self.records, NODES)
        self.down = set()
        self.metrics = Metrics()
        self.failover = Failover(settings_for(self.records), self.dns, lambda a: a not in self.down, self.metrics)
        self.failover.start()

    def run_times(self, count):
        for _ in range(count):
            self.failover.run_once()

    def test_writes_nothing_while_all_nodes_pass(self):
        self.run_times(3)
        self.assertEqual([], self.dns.writes)

    def test_removes_a_dead_node_from_both_zones_after_two_failed_runs(self):
        self.down.add(NODE_B)
        self.run_times(1)
        self.assertEqual([], self.dns.writes)
        self.run_times(1)
        self.assertEqual([(APPS, (NODE_A, NODE_C)), (SITE, (NODE_A, NODE_C))], self.dns.writes)

    def test_restores_a_node_after_three_good_runs(self):
        self.down.add(NODE_B)
        self.run_times(2)
        self.down.clear()
        self.run_times(2)
        self.assertEqual((NODE_A, NODE_C), self.dns.records[SITE])
        self.run_times(1)
        self.assertEqual(NODES, self.dns.records[SITE])

    def test_leaves_records_alone_when_every_check_fails(self):
        self.down.update(NODES)
        self.run_times(4)
        self.assertEqual(NODES, self.dns.records[APPS])

    def test_leaves_records_alone_when_most_checks_fail(self):
        self.down.update({NODE_B, NODE_C})
        self.run_times(4)
        self.assertEqual([], self.dns.writes)

    def test_reports_that_most_checks_fail(self):
        self.down.update({NODE_B, NODE_C})
        self.run_times(2)
        self.assertIn("dns_failover_no_majority 1", self.metrics.render())

    def test_an_error_in_one_zone_does_not_stop_the_other(self):
        self.down.add(NODE_B)
        self.dns.broken_zone = APPS.zone
        for _ in range(2):
            with self.assertRaises(DnsUpdateError):
                self.failover.run_once()
        self.assertEqual([(SITE, (NODE_A, NODE_C))], self.dns.writes)

    def test_a_truncated_answer_in_one_zone_does_not_stop_the_other(self):
        self.down.add(NODE_B)
        self.dns.broken_zone = APPS.zone
        self.dns.error = http.client.IncompleteRead(b"")
        for _ in range(2):
            with self.assertRaises(DnsUpdateError):
                self.failover.run_once()
        self.assertEqual([(SITE, (NODE_A, NODE_C))], self.dns.writes)

    def test_a_node_missing_from_dns_at_start_needs_three_good_runs(self):
        dns = FakeDns(self.records, (NODE_A, NODE_C))
        failover = Failover(settings_for(self.records), dns, lambda a: True, Metrics())
        failover.start()
        failover.run_once()
        self.assertEqual([], dns.writes)


class FakeResponse(io.BytesIO):
    def __enter__(self):
        return self

    def __exit__(self, *args):
        self.close()


class RecordingOpener:
    def __init__(self, bodies):
        self.bodies = list(bodies)
        self.requests = []

    def __call__(self, request, timeout):
        self.requests.append(request)
        body = self.bodies.pop(0)
        return FakeResponse(json.dumps(body).encode())


class HetznerDnsTest(unittest.TestCase):
    def test_reads_record_addresses(self):
        opener = RecordingOpener([{"rrset": {"records": [{"value": NODE_A}, {"value": NODE_B}]}}])
        addresses = HetznerDns("secret", opener).record_addresses(APPS)
        self.assertEqual((NODE_A, NODE_B), addresses)
        request = opener.requests[0]
        self.assertEqual("https://api.hetzner.cloud/v1/zones/example.org/rrsets/*.cloud/A", request.full_url)
        self.assertEqual("Bearer secret", request.get_header("Authorization"))

    def test_sets_records_and_waits_for_the_action(self):
        opener = RecordingOpener(
            [{"action": {"id": 7, "status": "running"}}, {"action": {"id": 7, "status": "success"}}]
        )
        with mock.patch.object(dns_failover.time, "sleep"):
            HetznerDns("secret", opener).set_record_addresses(SITE, (NODE_A,))
        set_request, poll_request = opener.requests
        self.assertEqual("https://api.hetzner.cloud/v1/zones/example.com/rrsets/@/A/actions/set_records", set_request.full_url)
        self.assertEqual({"records": [{"value": NODE_A}]}, json.loads(set_request.data))
        self.assertEqual("https://api.hetzner.cloud/v1/zones/actions/7", poll_request.full_url)

    def test_fails_when_the_action_ends_with_an_error(self):
        opener = RecordingOpener([{"action": {"id": 7, "status": "error"}}])
        dns = HetznerDns("secret", opener)
        with self.assertRaises(DnsUpdateError):
            dns.set_record_addresses(SITE, (NODE_A,))


class SettingsTest(unittest.TestCase):
    def setUp(self):
        self.environment = {
            "RECORDS": "example.org/*.cloud, example.com/@ ,example.com/www",
            "NODE_ADDRESSES": f"{NODE_A},{NODE_B}",
            "HEALTH_HOST": "node-health.example.org",
            "TOKEN_FILE": "/token",
        }

    def test_reads_records_of_two_zones_and_defaults(self):
        settings = Settings.from_environment(self.environment)
        self.assertEqual((APPS, SITE, Record(zone="example.com", name="www")), settings.records)
        self.assertEqual((NODE_A, NODE_B), settings.node_addresses)
        self.assertEqual(THRESHOLDS, settings.thresholds)
        self.assertEqual(30, settings.interval_seconds)

    def test_rejects_a_record_without_a_zone(self):
        for value in ("www", "/www", "example.org/"):
            with self.subTest(value), self.assertRaises(ConfigurationError):
                Settings.from_environment(self.environment | {"RECORDS": value})

    def test_rejects_a_missing_setting(self):
        with self.assertRaises(ConfigurationError):
            Settings.from_environment({"RECORDS": "example.org/www"})


class LivenessTest(unittest.TestCase):
    def is_alive_after(self, seconds):
        metrics = Metrics()
        with mock.patch.object(metrics, "seconds_since_loop", return_value=seconds):
            return is_loop_alive(metrics, 10)

    def test_stays_alive_while_the_api_hangs(self):
        self.assertTrue(self.is_alive_after(60))

    def test_is_not_alive_when_the_loop_stands_still(self):
        self.assertFalse(self.is_alive_after(130))


class MetricsTest(unittest.TestCase):
    def test_renders_node_and_record_metrics(self):
        metrics = Metrics()
        metrics.set_node_healthy(NODE_A, False)
        metrics.set_record_addresses(SITE, 2)
        metrics.count_removals(1)
        text = metrics.render()
        self.assertIn(f'dns_failover_node_healthy{{address="{NODE_A}"}} 0', text)
        self.assertIn('dns_failover_record_addresses{zone="example.com",name="@"} 2', text)
        self.assertIn("dns_failover_removals_total 1", text)


if __name__ == "__main__":
    unittest.main()
