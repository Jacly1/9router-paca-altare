#!/usr/bin/env python3
"""Download Paca binaries/assets from DockerHub image layers — no Docker needed.

Altare's existing app runtime is Node.js only (it does not run a Dockerfile),
so setup.sh uses this script to pull the exact files the combined Dockerfile
used to COPY out of the official pacaai/* images, straight from the Docker
Registry HTTP API with an anonymous pull token.

Only the wanted paths are extracted; base-OS layers (Alpine/Bun/Node) are
skipped. Layout produced under vendor/:

    vendor/bin/caddy            (from paca-web image, static Go binary)
    vendor/paca/api             (Go binary)
    vendor/paca/agent-runner    (Go binary) + vendor/paca/data/
    vendor/paca/web/            (SPA static files, was /srv)
    vendor/paca/realtime/       (Bun app: src/ + node_modules/)
    vendor/paca/mcp/            (Node app: build/ + node_modules/)

Usage: fetch-paca.py [vendor-dir] [paca-version]
Idempotent: if vendor/.paca-version already matches, exits immediately.
"""
import io
import json
import os
import platform
import sys
import tarfile
import urllib.request

VENDOR = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "vendor")
VERSION = sys.argv[2] if len(sys.argv) > 2 else "0.23.0"
MARKER = os.path.join(VENDOR, ".paca-version")

# image -> (skip first N base layers, {path-in-image: dest-under-vendor})
# Base layers are the Alpine/Bun/Node OS layers; everything we need lives in
# the later COPY layers. Verified against 0.23.0 layer listings.
IMAGES = {
    "pacaai/paca-api": (2, {"app/api": "paca/api"}),
    "pacaai/paca-web": (2, {"srv": "paca/web", "usr/bin/caddy": "bin/caddy"}),
    "pacaai/paca-realtime": (2, {"app": "paca/realtime"}),
    "pacaai/paca-agent-runner": (2, {"app/agent-runner": "paca/agent-runner",
                                     "app/data": "paca/data"}),
    "pacaai/paca-mcp": (2, {"app": "paca/mcp"}),
}

ARCH = {"x86_64": "amd64", "amd64": "amd64", "aarch64": "arm64", "arm64": "arm64"}.get(
    platform.machine(), "amd64")


def fetch(url, headers=None):
    req = urllib.request.Request(url, headers=headers or {})
    return urllib.request.urlopen(req, timeout=300)


def get_json(url, headers=None):
    with fetch(url, headers) as r:
        return json.load(r)


def pull_token(repo):
    url = ("https://auth.docker.io/token?service=registry.docker.io"
           f"&scope=repository:{repo}:pull")
    return get_json(url)["token"]


def manifest(repo, ref, token):
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": ("application/vnd.oci.image.index.v1+json,"
                   "application/vnd.docker.distribution.manifest.list.v2+json,"
                   "application/vnd.oci.image.manifest.v1+json,"
                   "application/vnd.docker.distribution.manifest.v2+json"),
    }
    doc = get_json(f"https://registry-1.docker.io/v2/{repo}/manifests/{ref}", headers)
    if "manifests" in doc:  # multi-arch index -> pick our architecture
        pick = next(m for m in doc["manifests"]
                    if m.get("platform", {}).get("architecture") == ARCH
                    and m.get("platform", {}).get("os") == "linux")
        doc = get_json(f"https://registry-1.docker.io/v2/{repo}/manifests/{pick['digest']}",
                       headers)
    return doc


def wanted(name, mapping):
    """Return destination path under VENDOR for a tar member, or None."""
    clean = name.lstrip("./")
    for src, dst in mapping.items():
        if clean == src:
            return os.path.join(VENDOR, dst)
        if clean.startswith(src + "/"):
            return os.path.join(VENDOR, dst, clean[len(src) + 1:])
    return None


def extract_layer(repo, digest, token, mapping):
    url = f"https://registry-1.docker.io/v2/{repo}/blobs/{digest}"
    with fetch(url, {"Authorization": f"Bearer {token}"}) as r:
        data = r.read()
    count = 0
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tf:
        for member in tf:
            dest = wanted(member.name, mapping)
            if dest is None:
                continue
            if member.isdir():
                os.makedirs(dest, exist_ok=True)
            elif member.isfile():
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                src = tf.extractfile(member)
                with open(dest, "wb") as out:
                    out.write(src.read())
                os.chmod(dest, member.mode & 0o777)
                count += 1
            # symlinks inside node_modules: recreate relative ones
            elif member.issym() and not os.path.isabs(member.linkname):
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                if os.path.lexists(dest):
                    os.remove(dest)
                os.symlink(member.linkname, dest)
                count += 1
    return count


def main():
    if os.path.exists(MARKER) and open(MARKER).read().strip() == VERSION:
        print(f"[fetch-paca] vendor already at Paca {VERSION}, skipping")
        return
    os.makedirs(VENDOR, exist_ok=True)
    total_mb = 0.0
    for repo, (skip, mapping) in IMAGES.items():
        token = pull_token(repo)
        doc = manifest(repo, VERSION, token)
        layers = [l for l in doc["layers"] if l["size"] > 1024][skip:]
        print(f"[fetch-paca] {repo}:{VERSION} ({ARCH}) — {len(layers)} layers")
        for layer in layers:
            total_mb += layer["size"] / 1048576
            n = extract_layer(repo, layer["digest"], token, mapping)
            print(f"  layer {layer['digest'][7:19]} "
                  f"{layer['size'] / 1048576:.1f} MB -> {n} files")
    for exe in ("bin/caddy", "paca/api", "paca/agent-runner"):
        path = os.path.join(VENDOR, exe)
        if not os.path.isfile(path):
            sys.exit(f"[fetch-paca] FATAL: {exe} missing after extraction")
        os.chmod(path, 0o755)
    with open(MARKER, "w") as f:
        f.write(VERSION + "\n")
    print(f"[fetch-paca] done, ~{total_mb:.0f} MB downloaded into {VENDOR}")


if __name__ == "__main__":
    main()
