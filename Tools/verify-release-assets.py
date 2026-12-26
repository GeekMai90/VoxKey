#!/usr/bin/env python3
"""
[INPUT]: GitHub Release JSON 文件路径、预期标签/草稿状态/提交与分架构打包目录或显式附件列表
[OUTPUT]: 严格核验 Release 元数据与全部附件上传状态、大小及 SHA-256（分架构 DMG 要求 API digest，其他附件缺失时回读），并内置 --self-test 模拟草稿测试
[POS]: 供 .github/workflows/release.yml 的 verify 与 publish 作业共用，彻底避免 stdin 与 heredoc 冲突
[PROTOCOL]: 变更时更新此头部，然后检查 AGENTS.md
"""
import argparse
import hashlib
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest().lower()


def download_asset_sha256_via_gh(repo: str, asset_id: int) -> str:
    cmd = [
        "gh",
        "api",
        "-H",
        "Accept: application/octet-stream",
        f"repos/{repo}/releases/assets/{asset_id}",
    ]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert proc.stdout is not None and proc.stderr is not None
    h = hashlib.sha256()
    while True:
        chunk = proc.stdout.read(65536)
        if not chunk:
            break
        h.update(chunk)
    stderr_bytes = proc.stderr.read()
    rc = proc.wait()
    if rc != 0:
        err_text = stderr_bytes.decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"Failed to download asset id={asset_id} via gh api (rc={rc}): {err_text}")
    return h.hexdigest().lower()


def verify_release_data(
    release: dict,
    expect_tag: str,
    expect_draft: bool,
    expected_assets: List[Tuple[str, int, str]],
    expect_target_commitish: Optional[str] = None,
    expect_release_id: Optional[int] = None,
    fetch_asset_sha256: Optional[Callable[[int, str], str]] = None,
) -> List[str]:
    if expect_release_id is not None and int(release.get("id", -1)) != expect_release_id:
        raise AssertionError(
            f"Release ID mismatch: remote={release.get('id')} expected={expect_release_id}"
        )
    if release.get("tag_name") != expect_tag:
        raise AssertionError(
            f"tag_name mismatch: remote={release.get('tag_name')!r} expected={expect_tag!r}"
        )
    if bool(release.get("draft")) != expect_draft:
        raise AssertionError(
            f"draft state mismatch: remote={release.get('draft')!r} expected={expect_draft!r}"
        )
    if bool(release.get("prerelease")):
        raise AssertionError("Release must not be marked prerelease")
    if expect_target_commitish:
        remote_commitish = str(release.get("target_commitish") or "")
        if remote_commitish != expect_target_commitish:
            raise AssertionError(
                f"target_commitish mismatch: remote={remote_commitish!r} expected={expect_target_commitish!r}"
            )

    assets_by_name: Dict[str, dict] = {}
    for item in release.get("assets", []):
        name = item.get("name")
        if name in assets_by_name:
            raise AssertionError(f"Duplicate asset name in release: {name}")
        assets_by_name[name] = item

    verified_names: List[str] = []
    for name, expected_size, expected_sha in expected_assets:
        expected_sha = expected_sha.lower()
        if len(expected_sha) != 64:
            raise AssertionError(f"Invalid expected SHA-256 for {name}: {expected_sha!r}")
        if name not in assets_by_name:
            raise AssertionError(f"Missing uploaded asset: {name}")
        asset = assets_by_name[name]
        if asset.get("state") != "uploaded":
            raise AssertionError(f"Asset {name} state is {asset.get('state')!r}, expected 'uploaded'")
        if int(asset.get("size", -1)) != expected_size:
            raise AssertionError(
                f"Asset {name} size mismatch: remote={asset.get('size')} expected={expected_size}"
            )

        digest = asset.get("digest")
        if isinstance(digest, str) and digest.strip():
            normalized = digest.strip().lower()
            if normalized != f"sha256:{expected_sha}":
                raise AssertionError(
                    f"Asset {name} API digest mismatch: remote={normalized} expected=sha256:{expected_sha}"
                )
        else:
            if fetch_asset_sha256 is None:
                raise AssertionError(
                    f"Asset {name} missing API digest and no read-back verifier configured"
                )
            asset_id = asset.get("id")
            if asset_id is None:
                raise AssertionError(f"Asset {name} missing id for read-back verification")
            actual_sha = fetch_asset_sha256(int(asset_id), name).lower()
            if actual_sha != expected_sha:
                raise AssertionError(
                    f"Asset {name} read-back SHA-256 mismatch: remote={actual_sha} expected={expected_sha}"
                )
        verified_names.append(name)

    return verified_names


def parse_asset_spec(spec: str) -> Tuple[str, int, str]:
    # Format: <name>::<local_file_path> OR <name>::<size_int>::<sha256_hex>
    parts = spec.split("::")
    if len(parts) == 2:
        name, path_str = parts
        p = Path(path_str)
        if not p.is_file():
            raise ValueError(f"Local asset file does not exist: {p}")
        return name, p.stat().st_size, sha256_file(p)
    if len(parts) == 3:
        name, size_str, sha_hex = parts
        return name, int(size_str), sha_hex.lower()
    raise ValueError(f"Invalid --asset format (expected name::path or name::size::sha256): {spec}")


def split_asset_specs(root: Path, tag: str, release: dict) -> List[Tuple[str, int, str]]:
    version = tag.removeprefix("v")
    specs = []
    for arch in ("arm64", "x86_64"):
        stem = f"VoxKey-{version}-{arch}"
        dmg = root / f"{stem}.dmg"
        sha = root / f"{stem}.dmg.sha256"
        manifest = root / f"{stem}.manifest.json"
        digest = sha256_file(dmg)
        data = json.loads(manifest.read_text(encoding="utf-8"))
        if (data.get("assetName") != dmg.name or data.get("version") != version
                or data.get("architectures") != [arch] or data.get("sha256") != digest
                or not data.get("appCDHash")):
            raise AssertionError(f"Wrong manifest for {dmg.name}")
        if sha.read_text(encoding="utf-8").split() != [digest, dmg.name]:
            raise AssertionError(f"Wrong checksum file for {dmg.name}")
        for path in (dmg, sha, manifest):
            specs.append((path.name, path.stat().st_size, sha256_file(path)))

    # 旧版优先选择 universal 并只读取正文首个摘要，不能混入旧包或依赖回读替代 DMG digest。
    assets = release.get("assets", [])
    if {item["name"] for item in assets} != {spec[0] for spec in specs}:
        raise AssertionError("Expected exactly two DMGs and their matching checksums and manifests")
    for item in assets:
        if item["name"].endswith(".dmg") and not str(item.get("digest") or "").strip():
            raise AssertionError(f"Missing DMG digest for legacy updaters: {item['name']}")
    return specs


def run_self_test() -> int:
    with tempfile.TemporaryDirectory(prefix="fk-verify-assets-test-") as td:
        root = Path(td)
        specs = []
        for arch in ("arm64", "x86_64"):
            stem = f"VoxKey-0.8.0-{arch}"
            dmg = root / f"{stem}.dmg"
            dmg.write_bytes(arch.encode())
            digest = sha256_file(dmg)
            sha = root / f"{stem}.dmg.sha256"
            sha.write_text(f"{digest}  {dmg.name}\n")
            manifest = root / f"{stem}.manifest.json"
            manifest.write_text(json.dumps(dict(version="0.8.0", assetName=dmg.name, appCDHash="a"*40,
                                                architectures=[arch], sha256=digest)))
            specs.extend(parse_asset_spec(f"{p.name}::{p}") for p in (dmg, sha, manifest))

        def make_release(assets: list, draft: bool = True) -> dict:
            return {
                "id": 123456,
                "tag_name": "v0.8.0",
                "target_commitish": "deadbeef" * 5,
                "draft": draft,
                "prerelease": False,
                "assets": assets,
            }

        full_assets = [
            {
                "id": 100 + idx,
                "name": name,
                "state": "uploaded",
                "size": size,
                "digest": f"sha256:{sha}",
            }
            for idx, (name, size, sha) in enumerate(specs)
        ]

        # 1) 六附件完整且摘要一致 -> 必须通过（含从文件读取 JSON，验证无 stdin 冲突）
        json_file = root / "draft-ok.json"
        json_file.write_text(json.dumps(make_release(full_assets)), encoding="utf-8")
        loaded = json.loads(json_file.read_text(encoding="utf-8"))
        assert split_asset_specs(root, "v0.8.0", loaded) == specs
        verified = verify_release_data(
            loaded,
            expect_tag="v0.8.0",
            expect_draft=True,
            expected_assets=specs,
            expect_target_commitish="deadbeef" * 5,
            expect_release_id=123456,
        )
        assert len(verified) == 6, f"Expected 6 verified assets, got {verified}"

        # 2) 缺失一个附件 -> 必须失败
        missing_failed = False
        try:
            verify_release_data(
                make_release(full_assets[:2]),
                expect_tag="v0.8.0",
                expect_draft=True,
                expected_assets=specs,
            )
        except AssertionError as e:
            missing_failed = "Missing uploaded asset" in str(e)
        assert missing_failed, "Missing asset case did not fail as expected"

        # 3) 任一附件摘要不符 -> 必须失败
        bad_digest_assets = [dict(a) for a in full_assets]
        bad_digest_assets[1]["digest"] = "sha256:" + ("0" * 64)
        bad_digest_failed = False
        try:
            verify_release_data(
                make_release(bad_digest_assets),
                expect_tag="v0.8.0",
                expect_draft=True,
                expected_assets=specs,
            )
        except AssertionError as e:
            bad_digest_failed = "digest mismatch" in str(e)
        assert bad_digest_failed, "Mismatched digest case did not fail as expected"

        # 4) 缺失 API digest 且无回读校验器 -> 必须失败（绝不跳过）
        no_digest_assets = [dict(a) for a in full_assets]
        no_digest_assets[2]["digest"] = None
        no_digest_failed = False
        try:
            verify_release_data(
                make_release(no_digest_assets),
                expect_tag="v0.8.0",
                expect_draft=True,
                expected_assets=specs,
                fetch_asset_sha256=None,
            )
        except AssertionError as e:
            no_digest_failed = "missing API digest" in str(e)
        assert no_digest_failed, "Missing digest without fallback must fail"

        # 5) 缺失 API digest 但回读 SHA-256 匹配 -> 通过；回读不匹配 -> 失败
        sha_map = {100 + idx: sha for idx, (_, _, sha) in enumerate(specs)}
        verified_fb = verify_release_data(
            make_release(no_digest_assets),
            expect_tag="v0.8.0",
            expect_draft=True,
            expected_assets=specs,
            fetch_asset_sha256=lambda aid, _n: sha_map[aid],
        )
        assert len(verified_fb) == 6

        fb_mismatch_failed = False
        try:
            verify_release_data(
                make_release(no_digest_assets),
                expect_tag="v0.8.0",
                expect_draft=True,
                expected_assets=specs,
                fetch_asset_sha256=lambda _aid, _n: "f" * 64,
            )
        except AssertionError as e:
            fb_mismatch_failed = "read-back SHA-256 mismatch" in str(e)
        assert fb_mismatch_failed, "Read-back SHA mismatch must fail"

        # 6) 公开态检查：draft=true 传入 expect_draft=false 必须失败
        draft_state_failed = False
        try:
            verify_release_data(
                make_release(full_assets, draft=True),
                expect_tag="v0.8.0",
                expect_draft=False,
                expected_assets=specs,
            )
        except AssertionError as e:
            draft_state_failed = "draft state mismatch" in str(e)
        assert draft_state_failed, "Draft mismatch must fail"

        def reject_split(assets: list) -> None:
            try:
                split_asset_specs(root, "v0.8.0", make_release(assets))
            except AssertionError:
                return
            raise AssertionError("Invalid split release accepted")

        reject_split(full_assets[:3])
        reject_split(full_assets + [{"name": "unexpected.dmg"}])
        reject_split([dict(a, digest=None) if a["name"].endswith("x86_64.dmg") else a for a in full_assets])
        (root / "VoxKey-0.8.0-x86_64.manifest.json").write_bytes((root / "VoxKey-0.8.0-arm64.manifest.json").read_bytes())
        reject_split(full_assets)

    print("verify-release-assets.py self-test passed (six assets, digest, read-back, draft state, split pairing)")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Verify GitHub Release metadata and all uploaded assets.")
    parser.add_argument("--self-test", action="store_true", help="Run offline mock draft verification tests")
    parser.add_argument("--release-json", help="Path to GitHub Release JSON file")
    parser.add_argument("--expect-tag", help="Expected release tag_name (e.g. v0.8.0)")
    parser.add_argument("--expect-draft", choices=["true", "false"], help="Expected draft boolean")
    parser.add_argument("--expect-target-commitish", help="Expected target_commitish")
    parser.add_argument("--expect-release-id", type=int, help="Expected numeric release ID")
    parser.add_argument("--repo", help="GitHub owner/repo for read-back SHA-256 fallback if API digest is missing")
    parser.add_argument("--split-dir", type=Path, help="Verify both native DMGs and their four sidecars")
    parser.add_argument("--asset", action="append", default=[], help="Expected asset spec: name::local_path or name::size::sha256")
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()

    if not args.release_json or not args.expect_tag or not args.expect_draft or bool(args.asset) == bool(args.split_dir):
        parser.error("--release-json, --expect-tag, --expect-draft, and either --split-dir or --asset are required")

    release_path = Path(args.release_json)
    release = json.loads(release_path.read_text(encoding="utf-8"))
    expected_assets = (split_asset_specs(args.split_dir, args.expect_tag, release)
                       if args.split_dir else [parse_asset_spec(s) for s in args.asset])
    fetcher = (lambda aid, _name: download_asset_sha256_via_gh(args.repo, aid)) if args.repo else None

    verified = verify_release_data(
        release=release,
        expect_tag=args.expect_tag,
        expect_draft=(args.expect_draft == "true"),
        expected_assets=expected_assets,
        expect_target_commitish=args.expect_target_commitish,
        expect_release_id=args.expect_release_id,
        fetch_asset_sha256=fetcher,
    )
    print(f"Release verification passed (id={release.get('id')}, tag={args.expect_tag}, draft={args.expect_draft}, assets={verified})")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        sys.exit(1)
