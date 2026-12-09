#!/usr/bin/env python3
"""Writes the packaged Info.plist from the source one plus release settings.

Settings come from the environment (build-app.sh loads release.env):
  PORTO_VERSION, PORTO_BUILD        numeric version and build, e.g. 1.2 and 7
  PORTO_UPDATE_FEED                 https://github.com/<owner>/<repo>/releases/latest/download/update.json
                                    (the source Info.plist already names Porto's own)
  SPARKLE_PUBLIC_KEY                the Ed25519 public key 1.0 shipped with (base64)
  PORTO_REPOSITORY, PORTO_WEBSITE   links for About, feedback and the tip jar
  REQUIRE_UPDATES=--release         fail unless the build can update itself and 1.0 can update to it

Porto 1.0 updates through Sparkle, and Sparkle refuses an update whose
Info.plist no longer carries a public key ("key rotation, not removal"). So a
release keeps SUPublicEDKey, and nothing else of Sparkle: no feed, no switches.

Everything is validated first; the source plist is never edited.
"""
import base64
import plistlib
import re
import sys
from pathlib import Path
from urllib.parse import urlsplit
import os

LOCAL_HOSTS = {"localhost", "127.0.0.1", "::1"}
FEED_KEY = "PortoUpdateFeed"


def check_url(name, value):
    url = urlsplit(value)
    secure = url.scheme == "https" or (url.scheme == "http" and url.hostname in LOCAL_HOSTS)
    if not secure or not url.hostname or url.username or url.password or url.query or url.fragment:
        raise ValueError(f"{name} must be an https URL without credentials, query or fragment")
    return value.rstrip("/")


def check_feed(value):
    """The updater only reads update.json among a GitHub repository's releases."""
    url = urlsplit(value)
    parts = url.path.split("/")
    if (url.scheme != "https" or url.hostname != "github.com" or url.port or url.username or url.password or url.query
            or url.fragment or "/releases/" not in url.path or parts[-1] != "update.json" or "." in parts or ".." in parts):
        raise ValueError("PORTO_UPDATE_FEED must be https://github.com/<owner>/<repo>/releases/latest/download/update.json")
    return value


def configure(info, env):
    feed = env.get("PORTO_UPDATE_FEED", "")
    if feed:
        info[FEED_KEY] = feed
    if info.get(FEED_KEY):
        check_feed(info[FEED_KEY])
    elif env.get("REQUIRE_UPDATES") == "--release":
        raise ValueError(f"A release needs {FEED_KEY} in Info.plist or PORTO_UPDATE_FEED")

    key = env.get("SPARKLE_PUBLIC_KEY", "")
    if key or env.get("REQUIRE_UPDATES") == "--release":
        try:
            decoded = base64.b64decode(key, validate=True)
        except ValueError:
            decoded = b""
        if len(decoded) != 32:
            raise ValueError("SPARKLE_PUBLIC_KEY must be the Ed25519 public key Porto 1.0 shipped with")
        info["SUPublicEDKey"] = key

    for variable, plist_key in (("PORTO_VERSION", "CFBundleShortVersionString"), ("PORTO_BUILD", "CFBundleVersion")):
        value = env.get(variable, "")
        if value:
            if not re.fullmatch(r"\d+(\.\d+){0,2}", value):
                raise ValueError(f"{variable} must be numeric, like 1.2 or 1.2.3")
            info[plist_key] = value
    # Releases are ordered by build number, so it is one whole number.
    if env.get("REQUIRE_UPDATES") == "--release" and not re.fullmatch(r"[1-9]\d*", str(info.get("CFBundleVersion", ""))):
        raise ValueError("A release's build (PORTO_BUILD) must be a whole number, like 2")

    for variable, plist_key in (("PORTO_REPOSITORY", "PortoRepository"), ("PORTO_WEBSITE", "PortoWebsite")):
        value = env.get(variable, "")
        if value:
            info[plist_key] = check_url(variable, value)
    return info


def main():
    if len(sys.argv) != 3:
        sys.exit("usage: configure.py <source Info.plist> <output Info.plist>")
    source, output = map(Path, sys.argv[1:])
    try:
        info = configure(plistlib.loads(source.read_bytes()), os.environ)
    except ValueError as error:
        sys.exit(f"configure.py: {error}")
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_bytes(plistlib.dumps(info, sort_keys=False))


if __name__ == "__main__":
    main()
