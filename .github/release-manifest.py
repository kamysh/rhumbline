"""Convert the release's SHA256SUMS into the pinned Nix binary manifest."""
import base64
import json
import re
import sys

tag = sys.argv[1]
if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
    sys.exit(f"Invalid release tag: {tag}")

hashes = {}
for line in sys.stdin:
    match = re.fullmatch(r"([0-9a-f]{64})  rhumbline-((?:aarch64|x86_64)-(?:linux|darwin))\.tar\.gz", line.strip())
    if not match or match[2] in hashes:
        sys.exit(f"Invalid or duplicate checksum: {line}")
    hashes[match[2]] = "sha256-" + base64.b64encode(bytes.fromhex(match[1])).decode()

if not hashes:
    sys.exit("Empty checksum list")
print(json.dumps({"version": tag[1:], "hashes": dict(sorted(hashes.items()))}, indent=2))
