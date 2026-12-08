import base64
import importlib.machinery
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
