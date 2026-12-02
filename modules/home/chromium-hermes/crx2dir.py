#!/usr/bin/env python3
"""Unpack a Chrome Web Store CRX into an extension Chromium can load.

Usage: crx2dir.py <file.crx> <out-dir> <expected-extension-id>

A CRX3 is "Cr24" + uint32(version) + uint32(header size) + protobuf header +
zip. Chromium derives the ID of an unpacked extension from its absolute path,
which changes at every rebuild; re-injecting the CRX's own public key into
manifest.json pins the ID to the Web Store one, so the extension keeps its
storage (logins, filters, settings) across rebuilds.

The CRX header carries several keys: the Web Store's own signing key (the same
for every extension) and the extension's own key, which is the one that hashes
to the Web Store ID. We pick the one that matches.
"""

import base64
import hashlib
import io
import json
import os
import struct
import sys
import zipfile


def varint(data, i):
    """Read a protobuf varint."""
    result = shift = 0
    while True:
        byte = data[i]
        i += 1
        result |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return result, i
        shift += 7


def split_crx(blob):
    """Return (header, zip bytes)."""
    if blob[:4] != b"Cr24":
        raise SystemExit("not a CRX (magic %r)" % blob[:8])
    version = struct.unpack("<I", blob[4:8])[0]
    if version == 3:
        size = struct.unpack("<I", blob[8:12])[0]
        return blob[12:12 + size], blob[12 + size:]
    key_len, sig_len = struct.unpack("<II", blob[8:16])
    return blob[16:16 + key_len], blob[16 + key_len + sig_len:]


def public_keys(header):
    """Every public_key found in the CrxFileHeader protobuf."""
    keys = []
    i = 0
    while i < len(header):
        tag, i = varint(header, i)
        field, wire = tag >> 3, tag & 7
        if wire == 2:
            size, i = varint(header, i)
            value, i = header[i:i + size], i + size
            if field in (2, 3):  # AsymmetricKeyProof: sha256_with_rsa, _ecdsa
                j = 0
                while j < len(value):
                    sub_tag, j = varint(value, j)
                    sub_field, sub_wire = sub_tag >> 3, sub_tag & 7
                    if sub_wire == 2:
                        sub_size, j = varint(value, j)
                        sub_value, j = value[j:j + sub_size], j + sub_size
                        if sub_field == 1:  # public_key
                            keys.append(sub_value)
                    elif sub_wire == 0:
                        _, j = varint(value, j)
        elif wire == 0:
            _, i = varint(header, i)
    return keys


def extension_id(key):
    """Chrome's ID: first 16 bytes of sha256(key), nibbles mapped to a-p."""
    digest = hashlib.sha256(key).hexdigest()[:32]
    return "".join(chr(ord("a") + int(nibble, 16)) for nibble in digest)


def main():
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    crx, out, expected = sys.argv[1:4]
    header, zip_bytes = split_crx(open(crx, "rb").read())
    keys = public_keys(header)
    if not keys:
        raise SystemExit("no public key in the CRX header")
    key = next((k for k in keys if extension_id(k) == expected), keys[-1])
    found = extension_id(key)
    if found != expected:
        raise SystemExit("CRX key mismatch: %s != %s" % (found, expected))
    os.makedirs(out, exist_ok=True)
    with zipfile.ZipFile(io.BytesIO(zip_bytes)) as archive:
        archive.extractall(out)
    manifest_path = os.path.join(out, "manifest.json")
    with open(manifest_path) as handle:
        manifest = json.load(handle)
    manifest["key"] = base64.b64encode(key).decode()
    with open(manifest_path, "w") as handle:
        json.dump(manifest, handle, indent=1)
    print("unpacked %s: %s %s" % (expected, manifest.get("name"),
                                  manifest.get("version")))


if __name__ == "__main__":
    main()
