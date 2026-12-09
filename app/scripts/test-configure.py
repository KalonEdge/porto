#!/usr/bin/env python3
"""python3 scripts/test-configure.py"""
import base64
import importlib.util
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("configure", Path(__file__).with_name("configure.py"))
configure = importlib.util.module_from_spec(spec)
spec.loader.exec_module(configure)

KEY = base64.b64encode(bytes(range(32))).decode()
FEED = "https://github.com/KalonEdge/porto/releases/latest/download/update.json"


class ConfigureTests(unittest.TestCase):
    def run_with(self, info=None, **env):
        base = {"CFBundleShortVersionString": "1.0", "CFBundleVersion": "1", "PortoUpdateFeed": FEED}
        return configure.configure(dict(base if info is None else info), env)

    def test_local_builds_need_nothing(self):
        self.assertEqual(self.run_with(), {"CFBundleShortVersionString": "1.0", "CFBundleVersion": "1", "PortoUpdateFeed": FEED})
        self.assertEqual(self.run_with(info={"CFBundleVersion": "1"}), {"CFBundleVersion": "1"})

    def test_release_requires_a_feed_and_the_key_of_1_0(self):
        with self.assertRaises(ValueError):
            self.run_with(REQUIRE_UPDATES="--release")
        with self.assertRaises(ValueError):
            self.run_with(info={"CFBundleVersion": "2"}, REQUIRE_UPDATES="--release", SPARKLE_PUBLIC_KEY=KEY)
        info = self.run_with(REQUIRE_UPDATES="--release", SPARKLE_PUBLIC_KEY=KEY)
        self.assertEqual((info["PortoUpdateFeed"], info["SUPublicEDKey"]), (FEED, KEY))
        # Nothing else of Sparkle is written.
        self.assertEqual([key for key in info if key.startswith("SU")], ["SUPublicEDKey"])

    def test_the_feed_is_update_json_among_github_releases(self):
        other = "https://github.com/me/fork/releases/latest/download/update.json"
        self.assertEqual(self.run_with(PORTO_UPDATE_FEED=other)["PortoUpdateFeed"], other)
        for bad in ["http://github.com/KalonEdge/porto/releases/latest/download/update.json",
                    "https://porto.example/releases/latest/download/update.json",
                    "http://localhost/releases/update.json",
                    "https://github.com/KalonEdge/porto/releases/latest/download/appcast.xml",
                    "https://github.com/KalonEdge/porto/update.json",
                    "https://github.com/KalonEdge/porto/releases/../../x/releases/update.json",
                    FEED + "?v=1", "https://user:pw@github.com/KalonEdge/porto/releases/latest/download/update.json"]:
            with self.subTest(feed=bad), self.assertRaises(ValueError):
                self.run_with(PORTO_UPDATE_FEED=bad)
            with self.subTest(plist=bad), self.assertRaises(ValueError):
                self.run_with(info={"PortoUpdateFeed": bad})

    def test_unsafe_keys_fail(self):
        for key in ["not base64!", base64.b64encode(b"short").decode()]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.run_with(SPARKLE_PUBLIC_KEY=key)

    def test_versions_are_numeric(self):
        info = self.run_with(PORTO_VERSION="1.2.3", PORTO_BUILD="42")
        self.assertEqual((info["CFBundleShortVersionString"], info["CFBundleVersion"]), ("1.2.3", "42"))
        for bad in ["1.2-beta", "v1", "1..2", "1.2.3.4"]:
            with self.subTest(version=bad), self.assertRaises(ValueError):
                self.run_with(PORTO_VERSION=bad)
        # Releases are ordered by a whole build number.
        for bad in ["1.2", "0", "02"]:
            with self.subTest(build=bad), self.assertRaises(ValueError):
                self.run_with(REQUIRE_UPDATES="--release", SPARKLE_PUBLIC_KEY=KEY, PORTO_BUILD=bad)

    def test_links(self):
        info = self.run_with(PORTO_REPOSITORY="https://github.com/me/porto/", PORTO_WEBSITE="http://localhost:8186")
        self.assertEqual(info["PortoRepository"], "https://github.com/me/porto")
        self.assertEqual(info["PortoWebsite"], "http://localhost:8186")
        for bad in ["http://porto.example", "ftp://porto.example", "https://porto.example/?ref=1", "porto.example"]:
            with self.subTest(website=bad), self.assertRaises(ValueError):
                self.run_with(PORTO_WEBSITE=bad)


if __name__ == "__main__":
    unittest.main(verbosity=1)
