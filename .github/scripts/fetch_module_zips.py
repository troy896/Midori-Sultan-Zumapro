#!/usr/bin/env python3
"""Fetch companion module .zip files for modules compiled into the kernel.

Resolution order per module:
1. GitHub Actions artifact from the exact cloned commit SHA (via nightly.link).
2. GitHub Actions artifact from the latest successful run on the target branch.
3. Latest GitHub Release asset matching the module pattern.

If an Actions artifact ZIP wraps a single inner .zip (e.g. vpnhide-bridge.zip),
it is automatically unwrapped and validated as a flashable module ZIP.
"""
from __future__ import annotations

import argparse
import io
import json
import os
import re
import sys
import urllib.error
import urllib.request
import zipfile
from pathlib import Path


def gh_headers(token: str | None) -> dict[str, str]:
    headers = {
        "User-Agent": "Midori-Cashiris-CI",
        "Accept": "application/vnd.github+json",
    }
    if token:
        headers["Authorization"] = f"Bearer {token}"
    return headers


def api_get_json(url: str, token: str | None) -> dict | list | None:
    req = urllib.request.Request(url, headers=gh_headers(token))
    try:
        with urllib.request.urlopen(req, timeout=25) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as exc:
        print(f"::warning::API request failed for {url}: {exc}", file=sys.stderr)
        return None


def download_bytes(url: str) -> bytes | None:
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            return resp.read()
    except (urllib.error.URLError, TimeoutError) as exc:
        print(f"::warning::Download failed for {url}: {exc}", file=sys.stderr)
        return None


def unwrap_and_validate_zip(raw: bytes, default_name: str) -> tuple[str, bytes] | None:
    try:
        with zipfile.ZipFile(io.BytesIO(raw)) as zf:
            names = zf.namelist()
            if len(names) == 1 and names[0].lower().endswith(".zip"):
                inner_name = Path(names[0]).name
                inner_bytes = zf.read(names[0])
                with zipfile.ZipFile(io.BytesIO(inner_bytes)) as inner_zf:
                    if not inner_zf.namelist():
                        return None
                return inner_name, inner_bytes
            if not names:
                return None
            return default_name, raw
    except zipfile.BadZipFile:
        return None


def find_artifact_in_runs(
    repo: str,
    runs: list[dict],
    art_re: re.Pattern[str],
    token: str | None,
) -> tuple[int, str] | None:
    for run in runs:
        if run.get("conclusion") != "success":
            continue
        arts_data = api_get_json(run["artifacts_url"], token)
        if not isinstance(arts_data, dict):
            continue
        for art in arts_data.get("artifacts", []):
            if art.get("expired"):
                continue
            name = art.get("name", "")
            if art_re.search(name):
                return int(run["id"]), name
    return None


def fetch_from_actions(
    repo: str,
    branch: str,
    sha: str,
    art_re: re.Pattern[str],
    token: str | None,
) -> tuple[str, bytes, str] | None:
    candidates: list[tuple[str, list[dict]]] = []
    if sha:
        data = api_get_json(
            f"https://api.github.com/repos/{repo}/actions/runs?head_sha={sha}&status=success&per_page=10",
            token,
        )
        if isinstance(data, dict) and data.get("workflow_runs"):
            candidates.append((f"commit {sha[:7]}", data["workflow_runs"]))

    data = api_get_json(
        f"https://api.github.com/repos/{repo}/actions/runs?branch={branch}&status=success&per_page=10",
        token,
    )
    if isinstance(data, dict) and data.get("workflow_runs"):
        candidates.append((f"branch {branch}", data["workflow_runs"]))

    for source_label, runs in candidates:
        found = find_artifact_in_runs(repo, runs, art_re, token)
        if not found:
            continue
        run_id, art_name = found
        filename = art_name if art_name.lower().endswith(".zip") else f"{art_name}.zip"
        url = f"https://nightly.link/{repo}/actions/runs/{run_id}/{art_name}.zip"
        raw = download_bytes(url)
        if not raw:
            continue
        unwrapped = unwrap_and_validate_zip(raw, filename)
        if unwrapped:
            final_name, final_bytes = unwrapped
            return final_name, final_bytes, f"Actions {source_label} run {run_id}"
    return None


def fetch_from_releases(
    repo: str,
    asset_re: re.Pattern[str],
    token: str | None,
) -> tuple[str, bytes, str] | None:
    releases = api_get_json(f"https://api.github.com/repos/{repo}/releases?per_page=5", token)
    if not isinstance(releases, list):
        return None
    for rel in releases:
        if rel.get("draft"):
            continue
        tag = rel.get("tag_name", "release")
        for asset in rel.get("assets", []):
            name = asset.get("name", "")
            if asset_re.search(name):
                raw = download_bytes(asset["browser_download_url"])
                if not raw:
                    continue
                unwrapped = unwrap_and_validate_zip(raw, name)
                if unwrapped:
                    final_name, final_bytes = unwrapped
                    return final_name, final_bytes, f"Release {tag}"
    return None


def fetch_release_apk(
    label: str,
    repo: str,
    asset_pattern: str,
    out_dir: Path,
    token: str | None,
) -> None:
    asset_re = re.compile(asset_pattern)
    releases = api_get_json(f"https://api.github.com/repos/{repo}/releases?per_page=5", token)
    if not isinstance(releases, list):
        print(f"::warning::Could not fetch {label} releases ({repo})")
        return
    for rel in releases:
        if rel.get("draft"):
            continue
        tag = rel.get("tag_name", "release")
        for asset in rel.get("assets", []):
            name = asset.get("name", "")
            if asset_re.search(name):
                raw = download_bytes(asset["browser_download_url"])
                if not raw:
                    continue
                try:
                    with zipfile.ZipFile(io.BytesIO(raw)) as zf:
                        if "AndroidManifest.xml" not in zf.namelist():
                            continue
                except zipfile.BadZipFile:
                    continue
                dest = out_dir / name
                dest.write_bytes(raw)
                print(f"[+] Bundled {label}: {name} ({len(raw)} bytes, Release {tag})")
                return
    print(f"::warning::Could not fetch {label} APK from {repo}")


def fetch_module(
    label: str,
    repo: str,
    branch: str,
    sha: str,
    art_pattern: str,
    asset_pattern: str,
    out_dir: Path,
    token: str | None,
    prefer_release: bool = False,
) -> None:
    art_re = re.compile(art_pattern)
    asset_re = re.compile(asset_pattern)

    if prefer_release:
        res = fetch_from_releases(repo, asset_re, token)
        if not res:
            res = fetch_from_actions(repo, branch, sha, art_re, token)
    else:
        res = fetch_from_actions(repo, branch, sha, art_re, token)
        if not res:
            res = fetch_from_releases(repo, asset_re, token)
    if not res:
        print(f"::warning::Could not fetch companion module zip for {label} ({repo})")
        return

    filename, data, source = res
    dest = out_dir / filename
    dest.write_bytes(data)
    print(f"[+] Bundled {label}: {filename} ({len(data)} bytes, {source})")


def main() -> int:
    parser = argparse.ArgumentParser(description="Fetch companion module ZIPs.")
    parser.add_argument("--out", required=True, help="Output directory for module ZIPs")
    parser.add_argument("--nomount-branch", default="master")
    parser.add_argument("--nomount-sha", default="")
    parser.add_argument("--vpnhide-sha", default="")
    parser.add_argument("--include-fgetpriority", action="store_true")
    parser.add_argument("--fgetpriority-sha", default="")
    parser.add_argument("--include-tosya", action="store_true")
    parser.add_argument("--tosya-sha", default="")
    parser.add_argument("--include-krizygisk", action="store_true")
    parser.add_argument("--include-midorisu-apk", action="store_true")
    parser.add_argument("--include-rkpscope", action="store_true")
    args = parser.parse_args()

    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")

    fetch_module(
        label="NoMount",
        repo="maxsteeel/nomount",
        branch=args.nomount_branch,
        sha=args.nomount_sha,
        art_pattern=r"^NoMount-",
        asset_pattern=r"^NoMount-.*\.zip$",
        out_dir=out_dir,
        token=token,
    )
    fetch_module(
        label="VPNHide Next",
        repo="soranerai/vpnhide_next_backend",
        branch="main",
        sha=args.vpnhide_sha,
        art_pattern=r"^vpnhide-bridge$",
        asset_pattern=r"^vpnhide-bridge\.zip$",
        out_dir=out_dir,
        token=token,
    )
    if args.include_fgetpriority:
        fetch_module(
            label="fgetpriority",
            repo="aerath-stuff/fgetpriority",
            branch="master",
            sha=args.fgetpriority_sha,
            art_pattern=r"^fgetpriority.*\.zip$",
            asset_pattern=r"^fgetpriority.*\.zip$",
            out_dir=out_dir,
            token=token,
        )
    if args.include_tosya:
        # Tosya v0.8.0+ enforces Viola dual-side auth against signed .ko manifests;
        # pin to our pre-Viola Netlink v11 built-in companion zip from build-40.
        url = "https://github.com/troy896/Midori-Sultan-Zumapro/releases/download/build-40/Tosya-v0.7.0-10214-builtin-arm64.zip"
        raw = download_bytes(url)
        if raw:
            unwrapped = unwrap_and_validate_zip(raw, "Tosya-v0.7.0-10214-builtin-arm64.zip")
            if unwrapped:
                fn, data = unwrapped
                (out_dir / fn).write_bytes(data)
                print(f"[+] Bundled Tosya: {fn} ({len(data)} bytes, Release build-40 pre-Viola ABI v11)")
            else:
                print("::warning::Downloaded Tosya built-in zip failed validation")
        else:
            print("::warning::Could not fetch Tosya built-in zip from build-40")
    if args.include_krizygisk:
        fetch_module(
            label="KriZygisk",
            repo="krilikd-factory/KriZygisk",
            branch="main",
            sha="",
            art_pattern=r"^KriZygisk-.*-release$",
            asset_pattern=r"^KriZygisk-.*-release\.zip$",
            out_dir=out_dir,
            token=token,
            prefer_release=True,
        )
    if args.include_midorisu_apk:
        fetch_release_apk(
            label="MidoriSU APK",
            repo="midori01/KernelSU",
            asset_pattern=r"^MidoriSU.*\.apk$",
            out_dir=out_dir,
            token=token,
        )
    if args.include_rkpscope:
        fetch_module(
            label="RKP-Scope",
            repo="midori01/RkpScope",
            branch="main",
            sha="",
            art_pattern=r"^RKP-Scope-",
            asset_pattern=r"^RKP-Scope-.*\.zip$",
            out_dir=out_dir,
            token=token,
            prefer_release=True,
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
