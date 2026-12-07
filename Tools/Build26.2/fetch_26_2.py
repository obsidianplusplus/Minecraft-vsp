"""Run the pinned AVPcraft downloader against the Mojang metadata used for this AOT build."""
import hashlib
from pathlib import Path
import sys
from urllib.request import urlopen
import json

METADATA = "ea228cdd1379853393fd73ad0a562c3f5eb7fd9d"
ASSETS = "a35ecceffb8b3443b5d2fb88ca6f93f9b1fbcbf9"
CLIENT = "2dc72797acbc1b63fc16a11c4ac393605f453754"
DOWNLOADER = "ec4c67a223c5c4fbde113f11faedaef2f0f2e59f5d3d45852f4387cc05c7dde2"


def mojang_json(digest, name):
    url = f"https://piston-meta.mojang.com/v1/packages/{digest}/{name}.json"
    with urlopen(url, timeout=45) as response:
        data = response.read()
    if hashlib.sha1(data).hexdigest() != digest:
        raise ValueError(f"Incorrect Mojang checksum for {name}.json")
    return json.loads(data)


if __name__ == "__main__":
    checkout = Path(sys.argv[1]).resolve()
    script = checkout / "work/native-image/scripts/m3a/fetch-inst.py"
    data = script.read_bytes()
    if hashlib.sha256(data).hexdigest() != DOWNLOADER:
        sys.exit("The supplied source checkout differs from the pinned AVPcraft downloader.")
    metadata = mojang_json(METADATA, "26.2")
    if metadata["downloads"]["client"]["sha1"] != CLIENT or metadata["assetIndex"]["sha1"] != ASSETS:
        sys.exit("Unexpected Minecraft 26.2 input identity")
    index = mojang_json(ASSETS, "32")
    original = data.decode("utf-8")
    # Keep upstream's downloads, library rules, ABI selection, integrity checks and mod manifest.
    lookup = """man = K.https_json(K.MANIFEST)
row = [r for r in man['versions'] if r['id'] == V][0]
vj = K.https_json(row['url'])"""
    source = original.replace(lookup, "vj = pinned_metadata")
    source = source.replace("idx = K.https_json(ai['url'])", "idx = pinned_index")
    sys.argv = [str(script), "26.2"]
    exec(compile(source, str(script), "exec"), {
        "__file__": str(script), "__name__": "__main__",
        "pinned_metadata": metadata, "pinned_index": index,
    })
