#!/usr/bin/env python3
"""Validate game_sdk docs coverage/links and server redlines."""

from __future__ import annotations

import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[4]
GAME_SDK_ROOT = REPO_ROOT / "server" / "game_sdk"
README_DOC = GAME_SDK_ROOT / "README.md"
SKILL_DOC = Path(__file__).resolve().parents[1] / "SKILL.md"
GAME_NODES = ("gate", "game")

LINK_RE = re.compile(r"\[[^\]]+\]\(([^)]+)\)")
HEADING_RE = re.compile(r"^#{1,6}\s+(.+?)\s*$")
SOCKET_BIND_RE = re.compile(r"\bsocket\.bind\b")
GETENV_RE = re.compile(r"\b(?:os|skynet)\.getenv\b")
GETENV_ALLOWED = {"server/game_sdk/src/lualib/game/config.lua"}


def github_slug(heading: str) -> str:
    text = heading.strip().lower()
    text = re.sub(r"`([^`]*)`", r"\1", text)
    text = re.sub(r"[^\w\u4e00-\u9fff\s-]", "", text)
    text = re.sub(r"\s+", "-", text)
    return text.strip("-")


def collect_headings(md_path: Path) -> set[str]:
    slugs: set[str] = set()
    in_code = False
    for line in md_path.read_text(encoding="utf-8").splitlines():
        if line.strip().startswith("```"):
            in_code = not in_code
            continue
        if in_code:
            continue
        match = HEADING_RE.match(line)
        if match:
            slugs.add(github_slug(match.group(1)))
    return slugs


def strip_code_blocks(text: str) -> str:
    out: list[str] = []
    in_code = False
    for line in text.splitlines():
        if line.strip().startswith("```"):
            in_code = not in_code
            continue
        if not in_code:
            out.append(line)
    return "\n".join(out)


def check_trailing_newline(path: Path, errors: list[str]) -> None:
    raw = path.read_bytes()
    rel = path.relative_to(REPO_ROOT)
    if b"\r\n" in raw:
        errors.append(f"{rel}: 换行符必须为 LF")
    if not raw.endswith(b"\n") or raw.endswith(b"\n\n"):
        errors.append(f"{rel}: 文件末尾必须有且仅有一个换行符")


def check_links(md_path: Path, errors: list[str]) -> set[Path]:
    resolved_targets: set[Path] = set()
    text = strip_code_blocks(md_path.read_text(encoding="utf-8"))
    heading_cache: dict[Path, set[str]] = {}
    for target in LINK_RE.findall(text):
        if target.startswith(("http://", "https://", "mailto:")):
            continue
        path_part, _, anchor = target.partition("#")
        dest = (md_path.parent / path_part).resolve() if path_part else md_path.resolve()
        if not dest.exists():
            errors.append(f"{md_path.relative_to(REPO_ROOT)}: 悬空链接 ({target})")
            continue
        resolved_targets.add(dest)
        if anchor and dest.is_file() and dest.suffix == ".md":
            if dest not in heading_cache:
                heading_cache[dest] = collect_headings(dest)
            if anchor.lower() not in heading_cache[dest]:
                anchor_pat = re.compile(rf'<a\s+id="{re.escape(anchor)}"\s*>', re.I)
                if not anchor_pat.search(dest.read_text(encoding="utf-8")):
                    errors.append(
                        f"{md_path.relative_to(REPO_ROOT)}: 找不到锚点 #{anchor} (目标 {dest.relative_to(REPO_ROOT)})"
                    )
    return resolved_targets


def check_redlines(errors: list[str]) -> int:
    roots = [GAME_SDK_ROOT / "src"] + [REPO_ROOT / "server" / node / "src" for node in GAME_NODES]
    scanned = 0
    for root in roots:
        if not root.is_dir():
            continue
        for lua_file in sorted(root.rglob("*.lua")):
            scanned += 1
            rel_repo = lua_file.relative_to(REPO_ROOT).as_posix()
            for lineno, line in enumerate(lua_file.read_text(encoding="utf-8").splitlines(), start=1):
                code_line = line.split("--", 1)[0]
                if SOCKET_BIND_RE.search(code_line):
                    errors.append(
                        f"禁止在 Skynet 服务中对管道使用 socket.bind (SB-004): {rel_repo}:{lineno}: {line.strip()}"
                    )
                if rel_repo not in GETENV_ALLOWED and GETENV_RE.search(code_line):
                    errors.append(
                        f"禁止在业务源码直接调用 os.getenv / skynet.getenv: {rel_repo}:{lineno}: {line.strip()}"
                    )
    return scanned


def main() -> int:
    errors: list[str] = []
    for doc in (README_DOC, SKILL_DOC, REPO_ROOT / "AGENTS.md", REPO_ROOT / "README.md"):
        if not doc.is_file():
            errors.append(f"缺少必要文档: {doc.relative_to(REPO_ROOT)}")
            continue
        check_trailing_newline(doc, errors)

    doc_targets = check_links(README_DOC, errors) if README_DOC.is_file() else set()
    for doc in (SKILL_DOC, REPO_ROOT / "AGENTS.md", REPO_ROOT / "README.md"):
        if doc.is_file():
            check_links(doc, errors)

    lua_files = sorted(GAME_SDK_ROOT.joinpath("src").rglob("*.lua"))
    for path in lua_files:
        if path.resolve() not in doc_targets:
            errors.append(f"game_sdk 文档未登记模块: {path.relative_to(GAME_SDK_ROOT)}")

    scanned = check_redlines(errors)
    if errors:
        print(f"game_sdk 自检失败（共 {len(errors)} 项）：", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(
        f"game_sdk 自检通过：已覆盖 {len(lua_files)} 个游戏公共层模块，"
        f"扫描 {scanned} 个服务端源码文件无 socket.bind 与 getenv 红线违规，全部文档链接有效。"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
