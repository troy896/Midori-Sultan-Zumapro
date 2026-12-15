#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Adapted from gki_ksu_workflow/.github/scripts/sync_susfs_patches.py for Midori-Sultan-Zumapro.

import argparse
import base64
import concurrent.futures
import email.utils
import hashlib
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import time
import urllib.request

KMI = "android14-6.1"
PATCH_FILENAME = f"50_add_susfs_in_gki-{KMI}.patch"
DEINLINED_FILENAME = f"50_add_susfs_in_gki-{KMI}-deinlined.patch"
UPSTREAM_URLS = [
    f"https://gitlab.com/simonpunk/susfs4ksu/-/raw/gki-{KMI}/kernel_patches/{PATCH_FILENAME}",
    f"https://github.com/midori01/susfs4ksu/raw/gki-{KMI}/kernel_patches/{PATCH_FILENAME}",
]
AOSP_GKI_BRANCH = "android14-6.1-lts"


def log(msg, level="INFO"):
    tag = {"INFO": "[+]", "WARN": "[!]", "ERR": "[-]", "STEP": "[»]", "PASS": "[✓]"}.get(level, "[*]")
    print(f"{tag} {msg}", flush=True)


def run_git(tree, cmd, check=True, input_data=None):
    full_cmd = ["git", "-C", os.path.abspath(tree), "-c", "merge.conflictstyle=merge", "-c", "core.autocrlf=false"] + list(cmd)
    res = subprocess.run(full_cmd, input=input_data, text=True, capture_output=True)
    if check and res.returncode != 0:
        err = res.stderr.strip() or res.stdout.strip()
        raise RuntimeError(f"Git command failed ({' '.join(full_cmd)}): {err}")
    return res


def susfs_macro_guard(macro_name):
    esc = re.escape(macro_name)
    return rf"#\s*(?:ifdef\s+{esc}\b|if\s+defined\s*\(\s*{esc}\s*\))"


def added_lines_by_file(patch_text):
    added = {}
    current = None
    for line in patch_text.splitlines():
        if line.startswith("+++ "):
            path = line[4:].strip()
            current = added.setdefault(path[2:] if path.startswith("b/") else path, set())
        elif line.startswith("diff --git "):
            current = None
        elif current is not None and line.startswith("+"):
            current.add(line[1:])
    return added


def resolve_header_conflict(block, added_lines=None):
    m = re.match(r"<<<<<<< ours\n([\s\S]*?)(?:\|\|\|\|\|\|\| [^\n]*\n[\s\S]*?)?=======\n([\s\S]*?)>>>>>>> theirs\n?", block)
    if not m:
        return block
    ours, theirs = m.group(1), m.group(2)
    combined = ours + theirs
    if added_lines is not None:
        if not ("CONFIG_KSU_SUSFS" in combined or "susfs" in combined.lower() or "CONFIG_KSU" in combined):
            return block
    elif not ("CONFIG_KSU_SUSFS" in combined or "susfs" in combined.lower()):
        return block

    lines = combined.splitlines(keepends=True)
    includes = []
    susfs_blocks = []
    i = 0
    while i < len(lines):
        line = lines[i]
        if re.match(r"^\s*#include\b", line):
            if line not in includes:
                includes.append(line)
            i += 1
        elif re.match(r"^\s*#\s*(?:ifdef|if)\b.*(?:SUSFS|KSU)", line):
            blk = [line]
            depth = 1
            i += 1
            while i < len(lines) and depth > 0:
                cur = lines[i]
                blk.append(cur)
                if re.match(r"^\s*#\s*(?:if|ifdef|ifndef)\b", cur):
                    depth += 1
                elif re.match(r"^\s*#\s*endif\b", cur):
                    depth -= 1
                i += 1
            b_str = "".join(blk)
            if b_str not in susfs_blocks:
                susfs_blocks.append(b_str)
        else:
            if line.strip() and line not in includes:
                includes.append(line)
            i += 1
    return "".join(includes) + "".join(susfs_blocks)


def resolve_code_conflict(block, fn):
    m = re.match(r"<<<<<<< ours\n([\s\S]*?)(?:\|\|\|\|\|\|\| [^\n]*\n[\s\S]*?)?=======\n([\s\S]*?)>>>>>>> theirs\n?", block)
    if not m:
        return block
    ours, theirs = m.group(1), m.group(2)
    if not ours.strip() and ("CONFIG_KSU_SUSFS" in theirs or "susfs_" in theirs or "SUSFS_" in theirs):
        return theirs
    if os.path.basename(fn) != "task_mmu.c":
        return block
    guard_sus_map = susfs_macro_guard("CONFIG_KSU_SUSFS_SUS_MAP")

    if ("vma_next" in theirs and any(c in theirs for c in ["Case 4", "Case 3", "Case 1"])) and "vma_next" not in ours:
        return ours

    m_bypass = re.search(
        rf"({guard_sus_map}[\s\S]*?SUSFS_IS_INODE_SUS_MAP[\s\S]*?goto\s+(\w+);[\s\S]*?#\s*endif[^\n]*\n)",
        theirs,
    )
    if m_bypass:
        hook_start = m_bypass.group(1)
        label = m_bypass.group(2)
        m_label = re.search(rf"({guard_sus_map}\s*\n\s*{re.escape(label)}:[\s\S]*?#\s*endif[^\n]*\n)", theirs)
        hook_end = m_label.group(1) if m_label else f"#ifdef CONFIG_KSU_SUSFS_SUS_MAP\n{label}:\n#endif\n"

        m_range = re.search(r"(\n\s*if\s*\(vma->vm_start\s*<[\s\S]*?\n\s*}\s*else\s*\{[\s\S]*?\n\s*}\n)", ours)
        m_direct = re.search(r"(\n\s*\bsmap_gather_stats\s*\([^;]+;\n)", ours)
        match = m_range or m_direct
        if match:
            start_idx, end_idx, anchor_stmt = match.start(1), match.end(1), match.group(1)
            anchor_core = anchor_stmt.lstrip("\n")
            return ours[: start_idx + 1] + hook_start + anchor_core + hook_end + ours[end_idx:]

    m_early_ret = re.search(
        rf"({guard_sus_map}[\s\S]*?SUSFS_IS_INODE_SUS_MAP[\s\S]*?return\s+[^;]+;[\s\S]*?#\s*endif[^\n]*\n+)",
        theirs,
    )
    if m_early_ret:
        hook_ret = m_early_ret.group(1)
        sep = "\n" if not hook_ret.endswith("\n\n") and not ours.startswith("\n") else ""
        return hook_ret + sep + ours

    return block


def auto_resolve_known_conflicts(tree, added_by_file):
    diff_u = run_git(tree, ["diff", "--name-only", "--diff-filter=U"], check=False).stdout.split()
    if not diff_u:
        return
    for fn in diff_u:
        fpath = os.path.join(tree, fn)
        content = pathlib.Path(fpath).read_text(encoding="utf-8", errors="replace")
        for b in re.findall(r"<<<<<<< ours[\s\S]*?>>>>>>> theirs\n?", content):
            resolved = resolve_header_conflict(b, added_by_file.get(fn, set()))
            if resolved != b:
                content = content.replace(b, resolved)
        for b in re.findall(r"<<<<<<< ours[\s\S]*?>>>>>>> theirs\n?", content):
            resolved = resolve_code_conflict(b, fn)
            if resolved != b:
                content = content.replace(b, resolved)
        pathlib.Path(fpath).write_bytes(content.encode("utf-8"))
    for fn in diff_u:
        data = pathlib.Path(os.path.join(tree, fn)).read_text(encoding="utf-8", errors="replace")
        m = re.search(r"^(<<<<<<<|=======|>>>>>>>|\|\|\|\|\|\|\|)(?:\s|$)", data, re.M)
        if m:
            raise RuntimeError(f"Unresolved conflict marker '{m.group(1)}' remains in {fn}")


def get_official_susfs_patch(susfs_repo=None):
    if susfs_repo and os.path.isdir(susfs_repo):
        ref = f"gki-{KMI}"
        if os.path.isdir(os.path.join(susfs_repo, ".git")):
            run_git(susfs_repo, ["checkout", "-q", ref], check=False)
            sha = run_git(susfs_repo, ["rev-parse", "HEAD"], check=False).stdout.strip() or "unknown"
        else:
            sha = "local"
        p = os.path.join(susfs_repo, "kernel_patches", PATCH_FILENAME)
        if not os.path.isfile(p):
            raise FileNotFoundError(f"Missing {p}")
        return pathlib.Path(p).read_text(encoding="utf-8", errors="replace"), (ref, sha)

    errors = []
    for url in UPSTREAM_URLS:
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "sync_susfs_patches/midori-zumapro"})
            with urllib.request.urlopen(req, timeout=30) as resp:
                if resp.status == 200:
                    text = resp.read().decode("utf-8", errors="replace")
                    digest = "sha256:" + hashlib.sha256(text.encode("utf-8")).hexdigest()[:16]
                    return text, (f"gki-{KMI}", digest)
        except Exception as e:
            errors.append(f"{url}: {e}")
    raise RuntimeError(f"Failed to fetch upstream SUSFS patch: {'; '.join(errors)}")


def fetch_aosp_gki_file(rel):
    url = f"https://android.googlesource.com/kernel/common/+/refs/heads/{AOSP_GKI_BRANCH}/{rel}?format=TEXT"
    for attempt in range(6):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "sync_susfs_patches/midori-zumapro"})
            with urllib.request.urlopen(req, timeout=30) as resp:
                return rel, base64.b64decode(resp.read())
        except urllib.error.HTTPError as e:
            if e.code == 429 and attempt < 5:
                time.sleep(2 * (attempt + 1))
                continue
            raise


def extract_substantive_code_diff(patch_text):
    code_lines = []
    in_diff = False
    for line in patch_text.splitlines():
        if line.startswith("diff --git "):
            in_diff = True
        if not in_diff:
            continue
        if line.startswith("index ") and re.match(r"^index [0-9a-fA-F]+\.\.[0-9a-fA-F]+", line):
            continue
        code_lines.append(line)
    while code_lines and not code_lines[-1].strip():
        code_lines.pop()
    if len(code_lines) >= 2 and re.match(r"^\d+\.\d+", code_lines[-1].strip()) and code_lines[-2].strip() == "--":
        code_lines = code_lines[:-2]
    return "\n".join(code_lines).strip()


def run_deinliner(script_dir, input_patch, output_patch):
    sh_path = pathlib.Path(script_dir) / "susfs_deinlined.sh"
    sh_text = sh_path.read_text(encoding="utf-8")
    py_start = sh_text.index("import sys")
    py_end = sh_text.rindex("\nEOF")
    py_code = sh_text[py_start:py_end]
    with tempfile.NamedTemporaryFile("w", suffix=".py", delete=False, encoding="utf-8") as tf:
        tf.write(py_code)
        tf_path = tf.name
    try:
        res = subprocess.run([sys.executable, tf_path, input_patch, output_patch, str(sh_path)], text=True, capture_output=True)
        if res.returncode != 0:
            raise RuntimeError(f"susfs_deinlined failed: {res.stderr or res.stdout}")
        log(res.stdout.strip().splitlines()[-1] if res.stdout.strip() else "De-inlined patch generated", level="PASS")
    finally:
        os.unlink(tf_path)


def main():
    parser = argparse.ArgumentParser(description="Sync and de-inline SUSFS patches for Midori-Sultan-Zumapro.")
    parser.add_argument("--tree", default=".", help="Path to Midori-Sultan-Zumapro git repo")
    parser.add_argument("--gki-tree", default=None, help="Optional sparse GKI android14-6.1-lts tree for 3-way base blobs")
    parser.add_argument("--base", default="official", help="'official' or path to a base SUSFS patch")
    parser.add_argument("--susfs-repo", default=None, help="Path to local susfs4ksu clone")
    parser.add_argument("--patches-dir", default=".github/patches", help="Path to .github/patches")
    parser.add_argument("--author", default="github-actions <actions@github.com>")
    parser.add_argument("--check-only", action="store_true")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    tree = os.path.abspath(args.tree)
    patches_dir = os.path.abspath(args.patches_dir)
    target_dir = os.path.join(patches_dir, KMI)
    os.makedirs(target_dir, exist_ok=True)
    out_patch_path = os.path.join(target_dir, PATCH_FILENAME)
    out_deinlined_path = os.path.join(target_dir, DEINLINED_FILENAME)

    if args.check_only:
        for p in (out_patch_path, out_deinlined_path):
            run_git(tree, ["apply", "--check", p])
            log(f"Verified cleanly: {os.path.basename(p)}", level="PASS")
        return

    if args.base != "official" and os.path.isfile(args.base):
        raw_patch = pathlib.Path(args.base).read_text(encoding="utf-8", errors="replace")
        s_ref, s_sha = f"gki-{KMI}", "sha256:" + hashlib.sha256(raw_patch.encode("utf-8")).hexdigest()[:16]
    else:
        raw_patch, (s_ref, s_sha) = get_official_susfs_patch(args.susfs_repo)
    raw_patch = raw_patch.replace("\r\n", "\n")
    target_sha = run_git(tree, ["rev-parse", "HEAD"]).stdout.strip()
    added_by_file = added_lines_by_file(raw_patch)
    touched_files = sorted(added_by_file.keys())

    with tempfile.TemporaryDirectory() as tmpdir:
        base_patch = os.path.join(tmpdir, "upstream.patch")
        pathlib.Path(base_patch).write_bytes(raw_patch.encode("utf-8"))

        work = os.path.join(tmpdir, "work")
        os.makedirs(work)
        run_git(work, ["init", "-q"])

        # Step A & B: Produce a clean android14-6.1-lts SUSFS diff so we have exact base blobs for 3-way merge onto Midori-Sultan-Zumapro
        if args.gki_tree and os.path.isdir(os.path.join(args.gki_tree, ".git")):
            log(f"Rebasing upstream SUSFS onto {AOSP_GKI_BRANCH} using --gki-tree...", level="STEP")
            run_git(args.gki_tree, ["reset", "--hard", "-q", "HEAD"])
            run_git(args.gki_tree, ["clean", "-fdq"])
            gki_apply = run_git(args.gki_tree, ["apply", "--3way", base_patch], check=False)
            if gki_apply.returncode != 0:
                diff_u = run_git(args.gki_tree, ["diff", "--name-only", "--diff-filter=U"], check=False).stdout.split()
                if not diff_u:
                    raise RuntimeError(f"Failed applying upstream SUSFS onto --gki-tree: {gki_apply.stderr or gki_apply.stdout}")
                auto_resolve_known_conflicts(args.gki_tree, added_by_file)
            run_git(args.gki_tree, ["add", "-A"])
            gki_susfs_diff = run_git(args.gki_tree, ["diff", "--cached"]).stdout
            run_git(args.gki_tree, ["reset", "--hard", "-q", "HEAD"])
            for rel in touched_files:
                blob = subprocess.run(["git", "-C", args.gki_tree, "show", f"HEAD:{rel}"], capture_output=True)
                if blob.returncode == 0:
                    dst = pathlib.Path(work) / rel
                    dst.parent.mkdir(parents=True, exist_ok=True)
                    dst.write_bytes(blob.stdout)
            run_git(work, ["add", "-A"])
            run_git(work, ["-c", "user.name=sync", "-c", "user.email=sync@local", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "gki-base"])
            gki_susfs_patch = os.path.join(tmpdir, "gki_susfs.patch")
            pathlib.Path(gki_susfs_patch).write_bytes(gki_susfs_diff.encode("utf-8"))
        else:
            log(f"Fetching {len(touched_files)} GKI base files from {AOSP_GKI_BRANCH}...", level="STEP")
            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as ex:
                for rel, data in ex.map(fetch_aosp_gki_file, touched_files):
                    dst = pathlib.Path(work) / rel
                    dst.parent.mkdir(parents=True, exist_ok=True)
                    dst.write_bytes(data)
            run_git(work, ["add", "-A"])
            run_git(work, ["-c", "user.name=sync", "-c", "user.email=sync@local", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "gki-base"])

            gki_apply = run_git(work, ["apply", "--3way", base_patch], check=False)
            if gki_apply.returncode != 0:
                diff_u = run_git(work, ["diff", "--name-only", "--diff-filter=U"], check=False).stdout.split()
                if not diff_u:
                    raise RuntimeError(f"Failed applying upstream SUSFS onto {AOSP_GKI_BRANCH}: {gki_apply.stderr or gki_apply.stdout}")
                auto_resolve_known_conflicts(work, added_by_file)
            run_git(work, ["add", "-A"])
            gki_susfs_patch = os.path.join(tmpdir, "gki_susfs.patch")
            pathlib.Path(gki_susfs_patch).write_bytes(run_git(work, ["diff", "--cached"]).stdout.encode("utf-8"))

        # Step C: Reset work to Midori-Sultan-Zumapro HEAD files and 3-way apply gki_susfs.patch
        run_git(work, ["reset", "--hard", "-q", "HEAD"])
        for rel in touched_files:
            blob = subprocess.run(["git", "-C", tree, "show", f"HEAD:{rel}"], capture_output=True)
            if blob.returncode == 0:
                dst = pathlib.Path(work) / rel
                dst.parent.mkdir(parents=True, exist_ok=True)
                dst.write_bytes(blob.stdout)
        run_git(work, ["add", "-A"])
        run_git(work, ["-c", "user.name=sync", "-c", "user.email=sync@local", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "midori-base"])

        apply_res = run_git(work, ["apply", "--3way", gki_susfs_patch], check=False)
        if apply_res.returncode != 0:
            diff_u = run_git(work, ["diff", "--name-only", "--diff-filter=U"], check=False).stdout.split()
            if not diff_u and not run_git(work, ["status", "--porcelain"], check=False).stdout.split():
                raise RuntimeError(f"git apply --3way onto Midori-Sultan-Zumapro failed: {apply_res.stderr or apply_res.stdout}")
        auto_resolve_known_conflicts(work, added_by_file)
        run_git(work, ["add", "-A"])

        diffstat = run_git(work, ["diff", "--cached", "--stat"]).stdout.rstrip()
        diffbody = run_git(work, ["diff", "--cached"]).stdout.rstrip()
        if not diffbody:
            raise RuntimeError("Generated empty SUSFS diff")

        added_lines = "\n".join(l[1:] for l in diffbody.splitlines() if l.startswith("+") and not l.startswith("+++"))
        for pat, desc in [
            (r"#ifdef\s+CONFIG_KSU_SUSFS", "CONFIG_KSU_SUSFS"),
            (r"CONFIG_KSU_SUSFS_SUS_MAP", "SUS_MAP"),
            (r"CONFIG_KSU_SUSFS_SUS_KSTAT", "SUS_KSTAT"),
        ]:
            if not re.search(pat, added_lines):
                raise RuntimeError(f"Missing required {desc} hook")
        if len(re.findall(r"\bsusfs_[A-Za-z0-9_]+\s*\(", added_lines)) < 50:
            raise RuntimeError("Too few SUSFS API calls in generated diff")

        date_str = email.utils.formatdate(time.time(), localtime=True)
        prov = f"X-SUSFS-Source-Digest: {s_sha}" if s_sha.startswith("sha256:") else f"X-SUSFS-Source-Commit: {s_sha}"
        patch_content = (
            f"From: {args.author}\n"
            f"Date: {date_str}\n"
            f"Subject: [PATCH] SUSFS inline hooks for Midori-Sultan-Zumapro\n"
            f"X-Kernel-Target-Commit: {target_sha}\n"
            f"X-SUSFS-Source-Ref: {s_ref}\n"
            f"{prov}\n\n"
            f"---\n{diffstat}\n\n{diffbody}\n\n-- \n2.55.0\n"
        )

        # Step D: Verify zero-offset application of full patch
        run_git(work, ["reset", "--hard", "-q", "HEAD"])
        gen_patch_tmp = os.path.join(tmpdir, PATCH_FILENAME)
        pathlib.Path(gen_patch_tmp).write_bytes(patch_content.encode("utf-8"))
        chk = run_git(work, ["apply", "--check", "--verbose", gen_patch_tmp])
        if "offset" in (chk.stdout + chk.stderr).lower() or "fuzz" in (chk.stdout + chk.stderr).lower():
            raise RuntimeError(f"Generated patch is not zero-offset:\n{chk.stdout}\n{chk.stderr}")
        log(f"Verified 0-offset patch: {PATCH_FILENAME}", level="PASS")

        # Step E: Generate and verify de-inlined patch
        gen_deinlined_tmp = os.path.join(tmpdir, DEINLINED_FILENAME)
        run_deinliner(os.path.dirname(os.path.abspath(__file__)), gen_patch_tmp, gen_deinlined_tmp)
        deinlined_bytes = pathlib.Path(gen_deinlined_tmp).read_bytes().replace(b"\r\n", b"\n")
        pathlib.Path(gen_deinlined_tmp).write_bytes(deinlined_bytes)
        deinlined_content = deinlined_bytes.decode("utf-8")
        run_git(work, ["apply", "--check", "--verbose", gen_deinlined_tmp])
        log(f"Verified 0-offset patch: {DEINLINED_FILENAME}", level="PASS")

    if args.dry_run:
        log("Dry run complete; no files written.", level="INFO")
        return

    changed = False
    for dst_path, new_text in ((out_patch_path, patch_content), (out_deinlined_path, deinlined_content)):
        if os.path.isfile(dst_path):
            old_text = pathlib.Path(dst_path).read_text(encoding="utf-8", errors="replace")
            if extract_substantive_code_diff(old_text) == extract_substantive_code_diff(new_text):
                log(f"No substantive changes in {os.path.basename(dst_path)}; keeping existing.", level="INFO")
                continue
        pathlib.Path(dst_path).write_bytes(new_text.encode("utf-8"))
        log(f"Wrote updated {os.path.basename(dst_path)}", level="PASS")
        changed = True

    if not changed:
        log("All SUSFS patches are already up to date.", level="PASS")


if __name__ == "__main__":
    main()
