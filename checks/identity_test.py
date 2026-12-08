import importlib.machinery
from pathlib import Path
import sys
import tempfile
import unittest

loader = importlib.machinery.SourceFileLoader("windbreak_identity", sys.argv[1])
identity = loader.load_module()
sys.argv = [sys.argv[0]]


class IdentityTests(unittest.TestCase):
    def test_default_user_without_seed(self):
        with tempfile.TemporaryDirectory() as temporary:
            identity.IDENTITY = Path(temporary)
            self.assertEqual(identity.seeded_identity(), ("user", "Windbreak User"))

    def test_operator_identity(self):
        with tempfile.TemporaryDirectory() as temporary:
            identity.IDENTITY = Path(temporary)
            (identity.IDENTITY / "passwd").write_text(
                "lab-admin:x:1000:1000:Lab Admin:/home/user:/bin/bash\n"
            )
            (identity.IDENTITY / "group").write_text("lab-admin:x:1000:\n")
            self.assertEqual(identity.seeded_identity(), ("lab-admin", "Lab Admin"))

    def test_wrong_ids_names_and_partial_seed_are_rejected(self):
        cases = [
            ("root:x:1000:1000:Root:/home/user:/bin/bash\n", "root:x:1000:\n"),
            ("lab-admin:x:1001:1000:Lab:/home/user:/bin/bash\n", "lab-admin:x:1000:\n"),
            ("lab-admin:x:1000:1000:Lab:/root:/bin/bash\n", "lab-admin:x:1000:\n"),
            ("lab-admin:x:1000:1000:Lab:/home/user:/bin/bash\n", None),
        ]
        for passwd, group in cases:
            with self.subTest(passwd=passwd), tempfile.TemporaryDirectory() as temporary:
                identity.IDENTITY = Path(temporary)
                (identity.IDENTITY / "passwd").write_text(passwd)
                if group is not None:
                    (identity.IDENTITY / "group").write_text(group)
                with self.assertRaises(ValueError):
                    identity.seeded_identity()


if __name__ == "__main__":
    unittest.main()
