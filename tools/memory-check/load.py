"""Client traffic for the memory check: `load.py <base-url> <layers> [picture-file]` fetches every slot the manifests list.

Prints "<slots served> <MB served>"; with a picture file it saves the newest radar slot there.
"""
import json
import sys
import urllib.request
from urllib.parse import urlparse

base, layers = sys.argv[1], sys.argv[2].split(",")


def get(path):
    with urllib.request.urlopen(base + path, timeout=20) as response:
        return response.read()


def links(node):
    """Every slot path (*.webp) anywhere in a manifest."""
    if isinstance(node, dict):
        for value in node.values():
            yield from links(value)
    elif isinstance(node, list):
        for value in node:
            yield from links(value)
    elif isinstance(node, str) and node.endswith(".webp"):
        yield urlparse(node).path


manifests = ["/v1/radar/latest.json", "/v1/radar/history.json"] + [f"/v1/layers/{layer}/latest.json" for layer in layers]
served, size = 0, 0
for manifest in manifests:
    try:
        paths = list(links(json.loads(get(manifest))))
    except OSError:
        continue
    for path in paths:
        try:
            size += len(get(path))
            served += 1
        except OSError:
            pass
if len(sys.argv) > 3:
    newest = list(links(json.loads(get("/v1/radar/latest.json"))))[0]
    with open(sys.argv[3], "wb") as picture:
        picture.write(get(newest))
print(served, size // 1_048_576)
