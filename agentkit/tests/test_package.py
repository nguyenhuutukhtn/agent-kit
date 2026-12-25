import unittest


class PackageImportTest(unittest.TestCase):
    def test_import(self):
        import agentkit
        self.assertTrue(agentkit.__doc__)


if __name__ == "__main__":
    unittest.main()
