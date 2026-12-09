import base64
import importlib.machinery
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

loader = importlib.machinery.SourceFileLoader("windbreak_seed", sys.argv[1])
seed = loader.load_module()
sys.argv = [sys.argv[0]]


def cloud_file(path, content, mode="0440"):
    return {
        "path": path,
        "encoding": "b64",
        "content": base64.b64encode(content).decode(),
        "owner": "root:user",
        "permissions": mode,
    }


class UserDataTests(unittest.TestCase):
    def test_json_and_yaml_operator_shapes(self):
        entry = cloud_file("/etc/windbreak/session.env", b"HOME=/home/user\n")
        for body in (
            json.dumps({"write_files": [entry]}),
            "write_files:\n"
            "- content: SE9NRT0vaG9tZS91c2VyCg==\n"
            "  encoding: b64\n"
            "  owner: root:user\n"
            "  path: /etc/windbreak/session.env\n"
            "  permissions: '0440'\n",
        ):
            with self.subTest(body=body):
                parsed = seed.parse_user_data("#cloud-config\n" + body)
                self.assertEqual(parsed[0]["content"], b"HOME=/home/user\n")
                self.assertEqual(parsed[0]["mode"], 0o440)

    def test_files_have_contract_contents_and_modes(self):
        entries = seed.parse_user_data(
            "#cloud-config\n"
            + json.dumps(
                {
                    "write_files": [
                        cloud_file("/run/windbreak/identity/passwd", b"user:x:1000:1000::/home/user:/bin/bash\n", "0444")
                    ]
                }
            )
        )
        with tempfile.TemporaryDirectory() as temporary, mock.patch.object(os, "fchown"):
            seed.write_files(entries, Path(temporary))
            destination = Path(temporary) / "run/windbreak/identity/passwd"
            self.assertEqual(destination.stat().st_mode & 0o777, 0o444)
            self.assertIn(b"user:x:1000:1000:", destination.read_bytes())

    def test_bad_user_data_is_rejected(self):
        valid = cloud_file("/etc/windbreak/session.env", b"x")
        cases = [
            {"write_files": [valid], "runcmd": []},
            {"write_files": [{**valid, "owner": "root:root"}]},
            {"write_files": [{**valid, "path": "/etc/passwd"}]},
            {"write_files": [{**valid, "content": "not base64!"}]},
            {"write_files": [valid, valid]},
        ]
        for data in cases:
            with self.subTest(data=data), self.assertRaises(ValueError):
                seed.parse_user_data("#cloud-config\n" + json.dumps(data))

    def test_each_path_rejects_a_different_mode(self):
        for path, mode in seed.ALLOWED_FILES.items():
            wrong_mode = "0444" if mode == "0440" else "0440"
            entry = cloud_file(path, b"x", wrong_mode)
            with self.subTest(path=path), self.assertRaises(ValueError):
                seed.parse_user_data("#cloud-config\n" + json.dumps({"write_files": [entry]}))

    def test_entry_count_and_content_size_are_capped(self):
        valid = cloud_file("/etc/windbreak/session.env", b"x")
        cases = [
            [],
            [valid] * (len(seed.ALLOWED_FILES) + 1),
            [cloud_file("/etc/windbreak/session.env", b"x" * (seed.MAX_CONTENT_SIZE + 1))],
        ]
        for entries in cases:
            with self.subTest(count=len(entries)), self.assertRaises(ValueError):
                seed.parse_user_data("#cloud-config\n" + json.dumps({"write_files": entries}))


class CommandTests(unittest.TestCase):
    def test_expected_failure_is_one_clean_line(self):
        with (
            mock.patch.object(seed, "main", side_effect=ValueError("windbreak-seed: bad\nreason")),
            mock.patch.object(sys, "stderr", new=io.StringIO()) as stderr,
            self.assertRaises(SystemExit) as raised,
        ):
            seed.run()
        self.assertEqual(raised.exception.code, 1)
        self.assertEqual(stderr.getvalue(), "windbreak-seed: bad reason\n")


class NetworkTests(unittest.TestCase):
    def setUp(self):
        self.network = """version: 2
ethernets:
  lan:
    match:
      macaddress: 10:66:6A:01:02:03
    addresses: [10.30.3.100/16]
    routes:
      - to: 0.0.0.0/0
        via: 10.30.0.1
    nameservers:
      addresses: [10.30.0.1]
"""

    def test_operator_network_config(self):
        rendered = seed.parse_network(self.network)
        self.assertEqual(len(rendered), 1)
        name, network = rendered[0]
        self.assertEqual(name, "lan")
        self.assertIn("MACAddress=10:66:6a:01:02:03", network)
        self.assertIn("Address=10.30.3.100/16", network)
        self.assertIn("Destination=0.0.0.0/0", network)
        self.assertIn("Gateway=10.30.0.1", network)
        self.assertIn("DNS=10.30.0.1", network)

    def test_operator_exact_bytes_with_dns_separate_from_gateway(self):
        operator_bytes = """version: 2
ethernets:
  lan:
    match:
      macaddress: 10:66:6a:84:09:78
    addresses: [10.30.3.100/16]
    routes:
      - to: 0.0.0.0/0
        via: 10.30.0.1
    nameservers:
      addresses: [10.20.100.14]
"""
        name, network = seed.parse_network(operator_bytes)[0]
        self.assertEqual(name, "lan")
        self.assertIn("Gateway=10.30.0.1", network)
        self.assertIn("DNS=10.20.100.14", network)

    def test_exactly_one_ethernet_is_required(self):
        empty = "version: 2\nethernets: {}\n"
        nic_body = self.network.split("  lan:\n", 1)[1]
        two_nics = self.network + "  second:\n" + nic_body.replace("6A:01", "6A:11")
        for network in (empty, two_nics):
            with self.subTest(network=network), self.assertRaises(ValueError):
                seed.parse_network(network)

    def test_unsupported_network_config_is_rejected(self):
        for old, new in (
            ("macaddress", "name"),
            ("to: 0.0.0.0/0", "to: 10.0.0.0/8"),
            ("addresses: [10.30.3.100/16]", "dhcp4: true"),
        ):
            with self.subTest(old=old), self.assertRaises(ValueError):
                seed.parse_network(self.network.replace(old, new))


if __name__ == "__main__":
    unittest.main()
