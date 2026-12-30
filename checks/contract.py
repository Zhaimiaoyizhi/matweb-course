"""Contract tests for a clean checkout with generated exercise rows."""
import json
import sys
from urllib.error import HTTPError
from urllib.request import build_opener, ProxyHandler

client = build_opener(ProxyHandler({}))
base = "http://127.0.0.1:" + (sys.argv[1] if len(sys.argv) > 1 else "5086") + "/api/"


def get(url, status=200):
    try:
        with client.open(base + url, timeout=12) as r:
            assert r.status == status
            return json.load(r)
    except HTTPError as e:
        assert e.code == status, (e.code, status)


directory = get("materials?limit=10")
assert directory["mode"] == "sample" and directory["total"] == 12
assert len(get("materials?limit=10&offset=10")["items"]) == 2
assert get("materials?q=000001")["items"][0]["id"] == 1
assert len(get("materials/1")["items"]) == 2
matches = get("materials/1?thickness_mm=10")["items"]
assert len(matches) == 1 and matches[0]["row_no"] == 2
row = matches[0]
proof = get("observations/{id}?version={version}&catalog={catalog}".format(**row))
assert proof["material"]["id"] == 1 and proof["block"]["row_no"] == 2
assert not get("materials/1?thickness_mm=30")["items"]
for param in ["limit=101", "offset=-1", "thickness_mm=NaN", "thickness_mm=0"]:
    get("materials/1?" + param, 400)
get("materials/0", 404)
print("PASS: exercise database, paging, thickness, evidence, bad requests")
