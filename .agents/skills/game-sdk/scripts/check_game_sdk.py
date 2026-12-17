#!/usr/bin/env python3
"""Validate game_sdk docs coverage/links and server redlines."""

from __future__ import annotations

import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[4]
GAME_SDK_ROOT = REPO_ROOT / "server" / "game_sdk"
DOCS_DIR = GAME_SDK_ROOT / "docs"
README_DOC = GAME_SDK_ROOT / "README.md"
PROTO_README_DOC = REPO_ROOT / "proto" / "README.md"
SKILL_DOC = Path(__file__).resolve().parents[1] / "SKILL.md"
GAME_NODES = ("gate", "game")

LINK_RE = re.compile(r"\[[^\]]+\]\(([^)]+)\)")
# 只匹配源码路径，保留 Markdown 的 #L1 等语义锚点。ASCII 边界允许行号紧接中文。
LINE_REF_RE = re.compile(
    r"(?:\.(?:lua|proto|py|c|h|sh|mk|config|ya?ml)|\b(?:makefile|dockerfile))"
    r"(?::|#L)\d+(?:C\d+)?\b",
    re.ASCII | re.IGNORECASE,
)
HEADING_RE = re.compile(r"^#{1,6}\s+(.+?)\s*$")
ANCHOR_RE = re.compile(r'<a\s+id="([^"]+)"\s*>', re.I)

SOCKET_BIND_RE = re.compile(r"\bsocket\.bind\b")
GETENV_RE = re.compile(r"\b(?:os|skynet)\.getenv\b")
GETENV_ALLOWED = {"server/game_sdk/src/lualib/game/config.lua"}

WEBSOCKET_RE = re.compile(r"\bhttp\.websocket\b")
WEBSOCKET_ALLOWED_PREFIXES = ("server/gate/src/",)
HTTPC_RE = re.compile(r"\bhttp\.httpc\b")
HTTPC_ALLOWED_PREFIXES = ("server/game_sdk/src/service/http_client/",)

GATE_DELIVER_KICK_ALLOWED_PREFIXES = (
    "server/game/src/service/agent/",
    "server/game/src/lualib/player/",
)
AT_GATE_RE = re.compile(
    r"""["']@gate["']|["']@["']\s*\.\.\s*[A-Za-z0-9_.]*gate[A-Za-z0-9_.]*"""
)
RPC_CALL_HEAD_RE = re.compile(
    r"\b(?:network_rpc|rpc|cluster)\.(?:send|call|call_timeout|call_no_timeout)\s*\("
)
DELIVER_LIT_RE = re.compile(r"""["']deliver["']""")
KICK_LIT_RE = re.compile(r"""["']kick["']""")
GATE_TARGET_RE = re.compile(
    r"""["']@?gate["']|\bgate_(?:node|service|boot)\b|\b(?:node|service)\s*=\s*["']@?gate["']"""
)

PLAYER_MODULES_PREFIX = "server/game/src/lualib/player/modules/"
SKYNET_CALL_RE = re.compile(r"\bskynet\.call\b")
SKYNET_SLEEP_RE = re.compile(r"\bskynet\.sleep\s*\(")
PRINT_CALL_RE = re.compile(r"(?:^|[^.\w:]|\b_G\.)print\s*\(")
DATABASE_ADDR_RE = re.compile(r"""["']\.database["']""")
REDIS_ADDR_RE = re.compile(r"""["']\.redis["']""")
HTTP_CLIENT_ADDR_RE = re.compile(r"""["']\.http_client["']""")
OS_TIME_RE = re.compile(r"\bos\.time\s*\(")
MARK_DIRTY_RE = re.compile(r"\bmark_dirty\s*\(")
ORM_INTERNAL_CALL_RE = re.compile(r"\borm\.(?:clear_dirty|commit_mongo)\s*\(")


def rel_repo_str(path: Path) -> str:
    try:
        return path.relative_to(REPO_ROOT).as_posix()
    except ValueError:
        return str(path)


def collect_anchors(md_path: Path) -> set[str]:
    text = md_path.read_text(encoding="utf-8")
    anchors = {a.lower() for a in ANCHOR_RE.findall(text)}
    in_code = False
    for line in text.splitlines():
        if line.strip().startswith("```"):
            in_code = not in_code
            continue
        if in_code:
            continue
        match = HEADING_RE.match(line)
        if not match:
            continue
        heading = match.group(1).strip().lower()
        clean = re.sub(r"`([^`]*)`", r"\1", heading)
        slug1 = re.sub(r"[^\w\u4e00-\u9fff\s-]", "", clean)
        slug1 = re.sub(r"\s+", "-", slug1).strip("-")
        anchors.add(slug1)
        slug2 = re.sub(r"[`*_~()（）【】「」、，。：:；;？！?!./\\]", "", heading)
        anchors.add(re.sub(r"\s+", "-", slug2).strip("-"))
    return anchors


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
    rel = rel_repo_str(path)
    if b"\r\n" in raw:
        errors.append(f"{rel}: 换行符必须为 LF")
    if not raw.endswith(b"\n") or raw.endswith(b"\n\n"):
        errors.append(f"{rel}: 文件末尾必须有且仅有一个换行符")


def check_no_line_refs(md_path: Path, errors: list[str]) -> None:
    text = strip_code_blocks(md_path.read_text(encoding="utf-8"))
    rel = rel_repo_str(md_path)
    for match in LINE_REF_RE.finditer(text):
        errors.append(
            f"{rel}: 文档禁止硬编码源码行号（请改为文件或符号名）: {match.group(0)}"
        )


def check_links(
    md_path: Path,
    anchor_cache: dict[Path, set[str]],
    errors: list[str],
) -> set[Path]:
    resolved_targets: set[Path] = set()
    text = strip_code_blocks(md_path.read_text(encoding="utf-8"))
    for target in LINK_RE.findall(text):
        if target.startswith(("http://", "https://", "mailto:")):
            continue
        path_part, _, anchor = target.partition("#")
        dest = (md_path.parent / path_part).resolve() if path_part else md_path.resolve()
        if not dest.exists():
            errors.append(f"{rel_repo_str(md_path)}: 悬空链接 ({target})")
            continue
        resolved_targets.add(dest)
        if anchor and dest.is_file() and dest.suffix == ".md":
            if dest not in anchor_cache:
                anchor_cache[dest] = collect_anchors(dest)
            if anchor.lower() not in anchor_cache[dest]:
                errors.append(
                    f"{rel_repo_str(md_path)}: 找不到锚点 #{anchor} (目标 {rel_repo_str(dest)})"
                )
    return resolved_targets


def _match_long_bracket(text: str, pos: int) -> int | None:
    """If text[pos:] begins with `[=*[` return number of `=` signs, else None."""
    if pos >= len(text) or text[pos] != "[":
        return None
    j = pos + 1
    while j < len(text) and text[j] == "=":
        j += 1
    if j < len(text) and text[j] == "[":
        return j - pos - 1
    return None


def strip_lua_comments(text: str) -> str:
    """Strip Lua line and block comments while preserving line count and string literals."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch in ("'", '"'):
            quote = ch
            out.append(ch)
            i += 1
            while i < n:
                c = text[i]
                out.append(c)
                i += 1
                if c == "\\" and i < n:
                    out.append(text[i])
                    i += 1
                elif c == quote:
                    break
            continue

        if ch == "[":
            eq = _match_long_bracket(text, i)
            if eq is not None:
                close_seq = "]" + ("=" * eq) + "]"
                end = text.find(close_seq, i + eq + 2)
                if end == -1:
                    out.append(text[i:])
                    break
                out.append(text[i : end + len(close_seq)])
                i = end + len(close_seq)
                continue

        if ch == "-" and i + 1 < n and text[i + 1] == "-":
            eq = _match_long_bracket(text, i + 2)
            if eq is not None:
                close_seq = "]" + ("=" * eq) + "]"
                end = text.find(close_seq, i + 2 + eq + 2)
                if end == -1:
                    comment_slice = text[i:]
                    out.append("\n" * comment_slice.count("\n"))
                    break
                comment_slice = text[i : end + len(close_seq)]
                out.append("\n" * comment_slice.count("\n"))
                i = end + len(close_seq)
                continue
            end = text.find("\n", i + 2)
            if end == -1:
                break
            i = end
            continue

        out.append(ch)
        i += 1
    return "".join(out)


def iter_rpc_calls(code_text: str) -> list[tuple[int, str]]:
    """Return `(lineno, args_text)` for each `(network_rpc|rpc|cluster).(send|call*)` call."""
    calls: list[tuple[int, str]] = []
    n = len(code_text)
    for match in RPC_CALL_HEAD_RE.finditer(code_text):
        lineno = code_text.count("\n", 0, match.start()) + 1
        i = match.end()
        depth = 1
        while i < n and depth > 0:
            ch = code_text[i]
            if ch in ("'", '"'):
                quote = ch
                i += 1
                while i < n:
                    c = code_text[i]
                    i += 1
                    if c == "\\" and i < n:
                        i += 1
                    elif c == quote:
                        break
                continue
            if ch == "[":
                eq = _match_long_bracket(code_text, i)
                if eq is not None:
                    close_seq = "]" + ("=" * eq) + "]"
                    end = code_text.find(close_seq, i + eq + 2)
                    i = n if end == -1 else end + len(close_seq)
                    continue
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
            i += 1
        args_text = code_text[match.end() : max(match.end(), i - 1)]
        end_lineno = code_text.count("\n", 0, max(match.end(), i - 1)) + 1
        calls.append((lineno, end_lineno, args_text))
    return calls


def check_lua_source_redlines(rel_repo: str, raw_text: str, errors: list[str]) -> None:
    raw_lines = raw_text.splitlines()
    code_text = strip_lua_comments(raw_text)
    code_lines = code_text.splitlines()

    allow_ws = rel_repo.startswith(WEBSOCKET_ALLOWED_PREFIXES)
    allow_httpc = rel_repo.startswith(HTTPC_ALLOWED_PREFIXES)
    in_player_module = rel_repo.startswith(PLAYER_MODULES_PREFIX)
    allow_gate_direct = rel_repo.startswith(GATE_DELIVER_KICK_ALLOWED_PREFIXES) and not in_player_module
    rpc_calls = iter_rpc_calls(code_text) if not allow_gate_direct else []

    for lineno, code_line in enumerate(code_lines, start=1):
        raw_line = raw_lines[lineno - 1].strip() if lineno - 1 < len(raw_lines) else code_line.strip()
        if SOCKET_BIND_RE.search(code_line):
            errors.append(
                f"禁止在 Skynet 服务中对管道使用 socket.bind (SB-004): {rel_repo}:{lineno}: {raw_line}"
            )
        if rel_repo not in GETENV_ALLOWED and GETENV_RE.search(code_line):
            errors.append(
                f"禁止在业务源码直接调用 os.getenv / skynet.getenv: {rel_repo}:{lineno}: {raw_line}"
            )
        if not allow_ws and WEBSOCKET_RE.search(code_line):
            errors.append(
                f"禁止在 server/gate/src/ 之外引用 http.websocket: {rel_repo}:{lineno}: {raw_line}"
            )
        if not allow_httpc and HTTPC_RE.search(code_line):
            errors.append(
                f"禁止绕过 .http_client 直接调用 http.httpc（规避 SB-005 证书与同步 DNS 风险）: {rel_repo}:{lineno}: {raw_line}"
            )
        if not allow_gate_direct and AT_GATE_RE.search(code_line):
            errors.append(
                f"禁止绕过 agent 直接寻址 @gate 发送 deliver/kick（请改用 game.push）: {rel_repo}:{lineno}: {raw_line}"
            )

        if in_player_module:
            if SKYNET_CALL_RE.search(code_line):
                errors.append(
                    f"禁止在玩家模块内使用裸 skynet.call: {rel_repo}:{lineno}: {raw_line}"
                )
            if SKYNET_SLEEP_RE.search(code_line):
                errors.append(
                    f"禁止在玩家模块内调用裸 skynet.sleep()（请改用 self:timer_after()，避免阻塞玩家串行队列）: {rel_repo}:{lineno}: {raw_line}"
                )
            if PRINT_CALL_RE.search(code_line):
                errors.append(
                    f"禁止在玩家模块内调用 print()（请改用 log）: {rel_repo}:{lineno}: {raw_line}"
                )
            if DATABASE_ADDR_RE.search(code_line):
                errors.append(
                    f"禁止在玩家模块内直接访问 .database（请直接修改 ORM 托管的 self.data）: {rel_repo}:{lineno}: {raw_line}"
                )
            if MARK_DIRTY_RE.search(code_line):
                errors.append(
                    f"禁止在玩家模块内手动调用 mark_dirty()（已由 mongodb-orm 自动追踪 self.data 变更）: {rel_repo}:{lineno}: {raw_line}"
                )
            if ORM_INTERNAL_CALL_RE.search(code_line):
                errors.append(
                    f"禁止在玩家模块内调用 orm.clear_dirty / orm.commit_mongo（脏状态由存档框架统一管理）: {rel_repo}:{lineno}: {raw_line}"
                )
            if REDIS_ADDR_RE.search(code_line):
                errors.append(
                    f"禁止在玩家模块内直接访问 .redis（请经公共门面或在非队列服务调用）: {rel_repo}:{lineno}: {raw_line}"
                )
            if HTTP_CLIENT_ADDR_RE.search(code_line):
                errors.append(
                    f"禁止在玩家模块内同步访问 .http_client（外部 HTTP 须放 keyed_queue 外调用）: {rel_repo}:{lineno}: {raw_line}"
                )
            if OS_TIME_RE.search(code_line):
                errors.append(
                    f"禁止在玩家模块内直接调用 os.time()（请改用 game.clock.now()）: {rel_repo}:{lineno}: {raw_line}"
                )

    if not allow_gate_direct:
        for lineno, _end_lineno, args_text in rpc_calls:
            raw_line = raw_lines[lineno - 1].strip() if lineno - 1 < len(raw_lines) else ""
            if DELIVER_LIT_RE.search(args_text):
                errors.append(
                    f"禁止绕过 agent 直接向网关发送 deliver（请改用 game.push）: {rel_repo}:{lineno}: {raw_line}"
                )
            elif KICK_LIT_RE.search(args_text) and GATE_TARGET_RE.search(args_text):
                errors.append(
                    f"禁止绕过 agent 直接向 gate 发送 kick（请改用 game.push.kick）: {rel_repo}:{lineno}: {raw_line}"
                )


def check_redlines(errors: list[str]) -> int:
    roots = [GAME_SDK_ROOT / "src"] + [REPO_ROOT / "server" / node / "src" for node in GAME_NODES]
    scanned = 0
    for root in roots:
        if not root.is_dir():
            continue
        for lua_file in sorted(root.rglob("*.lua")):
            scanned += 1
            rel_repo = rel_repo_str(lua_file)
            raw_text = lua_file.read_text(encoding="utf-8")
            check_lua_source_redlines(rel_repo, raw_text, errors)
    return scanned


VAR_DEFAULT_RE = re.compile(r"^\$\{[A-Za-z_][A-Za-z0-9_]*:-?([^}]+)\}$")
VAR_NAME_RE = re.compile(r"^\$\{?([A-Za-z_][A-Za-z0-9_]*)(?:[:?+-][^}]*)?\}?$")


def _strip_yaml_comment(line: str) -> str:
    in_quote: str | None = None
    for i, ch in enumerate(line):
        if in_quote:
            if ch == "\\" and in_quote == '"':
                continue
            if ch == in_quote:
                in_quote = None
        else:
            if ch in ("'", '"'):
                in_quote = ch
            elif ch == "#" and (i == 0 or line[i - 1].isspace()):
                return line[:i]
    return line


def _unquote_yaml_scalar(raw: str) -> str:
    val = raw.strip()
    if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
        return val[1:-1].strip()
    return val


def _split_port_spec(spec: str) -> list[str]:
    parts: list[str] = []
    buf: list[str] = []
    brace_depth = 0
    bracket_depth = 0
    i = 0
    while i < len(spec):
        ch = spec[i]
        if ch == "$" and i + 1 < len(spec) and spec[i + 1] == "{":
            brace_depth += 1
            buf.append("${")
            i += 2
            continue
        if ch == "}" and brace_depth > 0:
            brace_depth -= 1
            buf.append(ch)
            i += 1
            continue
        if ch == "[":
            bracket_depth += 1
            buf.append(ch)
            i += 1
            continue
        if ch == "]" and bracket_depth > 0:
            bracket_depth -= 1
            buf.append(ch)
            i += 1
            continue
        if ch == ":" and brace_depth == 0 and bracket_depth == 0:
            parts.append("".join(buf))
            buf = []
            i += 1
            continue
        buf.append(ch)
        i += 1
    parts.append("".join(buf))
    return parts


def _parse_port_tokens(raw: str) -> tuple[set[int], set[str]]:
    token = _unquote_yaml_scalar(raw)
    if "/" in token:
        token = token.split("/", 1)[0].strip()
    ints: set[int] = set()
    vars_seen: set[str] = set()
    m_def = VAR_DEFAULT_RE.match(token)
    if m_def:
        inner = m_def.group(1).strip()
        if inner.isdigit():
            ints.add(int(inner))
    m_var = VAR_NAME_RE.match(token)
    if m_var:
        vars_seen.add(m_var.group(1))
    if token.isdigit():
        ints.add(int(token))
    elif "-" in token:
        lo, hi = token.split("-", 1)
        if lo.strip().isdigit() and hi.strip().isdigit():
            a, b = int(lo.strip()), int(hi.strip())
            if a <= b and b - a <= 65535:
                ints.update(range(a, b + 1))
    return ints, vars_seen


def _extract_container_port_spec(entry: str) -> str:
    cleaned = _unquote_yaml_scalar(entry)
    parts = _split_port_spec(cleaned)
    return parts[-1].strip() if parts else ""


def check_compose_admin_ports_text(rel_path: str, text: str, errors: list[str]) -> None:
    """Reject publishing a service's `skynet.metrics.port` admin port in Compose `ports:`."""
    services_indent: int | None = None
    svc_indent: int | None = None
    current_svc: str | None = None
    section: str | None = None
    section_indent: int | None = None

    svc_metrics_port: dict[str, str] = {}
    svc_published_ports: dict[str, list[str]] = {}

    for raw_line in text.splitlines():
        line = _strip_yaml_comment(raw_line).rstrip()
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip(" "))
        stripped = line.strip()

        if services_indent is None:
            if stripped == "services:":
                services_indent = indent
            continue

        if indent <= services_indent:
            services_indent = None
            svc_indent = None
            current_svc = None
            section = None
            section_indent = None
            if stripped == "services:":
                services_indent = indent
            continue

        if svc_indent is None or indent == svc_indent:
            if stripped.endswith(":") and not stripped.startswith("-"):
                svc_indent = indent
                current_svc = stripped[:-1].strip()
                section = None
                section_indent = None
                svc_published_ports.setdefault(current_svc, [])
            continue

        if current_svc is None:
            continue

        if section_indent is not None and indent <= section_indent:
            section = None
            section_indent = None

        if section is None:
            if stripped.startswith("labels:"):
                section = "labels"
                section_indent = indent
                rest = stripped[len("labels:") :].strip()
                if rest.startswith("[") and rest.endswith("]"):
                    for item in rest[1:-1].split(","):
                        val = _unquote_yaml_scalar(item)
                        if val.startswith("skynet.metrics.port="):
                            svc_metrics_port[current_svc] = val.split("=", 1)[1].strip()
                    section = None
                    section_indent = None
            elif stripped.startswith("ports:"):
                section = "ports"
                section_indent = indent
                rest = stripped[len("ports:") :].strip()
                if rest.startswith("[") and rest.endswith("]"):
                    for item in rest[1:-1].split(","):
                        if item.strip():
                            svc_published_ports[current_svc].append(_extract_container_port_spec(item))
                    section = None
                    section_indent = None
            continue

        if section == "labels":
            if stripped.startswith("- "):
                item = _unquote_yaml_scalar(stripped[2:])
                if item.startswith("skynet.metrics.port="):
                    svc_metrics_port[current_svc] = item.split("=", 1)[1].strip()
            elif ":" in stripped:
                key, val = stripped.split(":", 1)
                if _unquote_yaml_scalar(key) == "skynet.metrics.port":
                    svc_metrics_port[current_svc] = _unquote_yaml_scalar(val)
        elif section == "ports":
            if stripped.startswith("- "):
                item = stripped[2:].strip()
                if item.startswith("target:"):
                    svc_published_ports[current_svc].append(_unquote_yaml_scalar(item[len("target:") :]))
                else:
                    svc_published_ports[current_svc].append(_extract_container_port_spec(item))
            elif stripped.startswith("target:"):
                svc_published_ports[current_svc].append(_unquote_yaml_scalar(stripped[len("target:") :]))

    for svc, metric_port_raw in svc_metrics_port.items():
        m_ints, m_vars = _parse_port_tokens(metric_port_raw)
        for pub_raw in svc_published_ports.get(svc, []):
            p_ints, p_vars = _parse_port_tokens(pub_raw)
            if (m_ints & p_ints) or (m_vars & p_vars):
                errors.append(
                    f"禁止将带 skynet.metrics.port 标签的 admin 端口映射到宿主机: "
                    f"{rel_path} service={svc} port={metric_port_raw}"
                )


def check_compose_redlines(errors: list[str]) -> int:
    server_root = REPO_ROOT / "server"
    scanned = 0
    if not server_root.is_dir():
        return 0
    for path in sorted(server_root.rglob("*")):
        if not path.is_file():
            continue
        rel = rel_repo_str(path)
        if rel.startswith("server/skynet_base/") or "/3rd/" in rel:
            continue
        name = path.name.lower()
        if not (
            (name.startswith("compose") or name.startswith("docker-compose"))
            and (name.endswith(".yml") or name.endswith(".yaml"))
        ):
            continue
        scanned += 1
        check_compose_admin_ports_text(rel, path.read_text(encoding="utf-8"), errors)
    return scanned


def main() -> int:
    errors: list[str] = []
    anchor_cache: dict[Path, set[str]] = {}

    required_docs = (
        README_DOC,
        SKILL_DOC,
        PROTO_README_DOC,
        REPO_ROOT / "AGENTS.md",
        REPO_ROOT / "README.md",
    )
    for doc in required_docs:
        if not doc.is_file():
            errors.append(f"缺少必要文档: {rel_repo_str(doc)}")
            continue
        check_trailing_newline(doc, errors)
        check_no_line_refs(doc, errors)

    if not DOCS_DIR.is_dir():
        errors.append("缺少游戏公共层主题手册目录: server/game_sdk/docs/")
    topic_docs = sorted(DOCS_DIR.glob("*.md")) if DOCS_DIR.is_dir() else []
    if not topic_docs:
        errors.append("游戏公共层主题手册目录为空: server/game_sdk/docs/")

    readme_targets = check_links(README_DOC, anchor_cache, errors) if README_DOC.is_file() else set()
    skill_targets = check_links(SKILL_DOC, anchor_cache, errors) if SKILL_DOC.is_file() else set()
    if PROTO_README_DOC.is_file():
        check_links(PROTO_README_DOC, anchor_cache, errors)
        proto_resolved = PROTO_README_DOC.resolve()
        if proto_resolved not in readme_targets:
            errors.append("server/game_sdk/README.md 未导航到协议文档: proto/README.md")
        if proto_resolved not in skill_targets:
            errors.append(".agents/skills/game-sdk/SKILL.md 未导航到协议文档: proto/README.md")

    for doc in (REPO_ROOT / "AGENTS.md", REPO_ROOT / "README.md"):
        if doc.is_file():
            check_links(doc, anchor_cache, errors)

    topic_link_targets: set[Path] = set()
    for topic in topic_docs:
        check_trailing_newline(topic, errors)
        check_no_line_refs(topic, errors)
        topic_link_targets |= check_links(topic, anchor_cache, errors)
        resolved = topic.resolve()
        if resolved not in readme_targets:
            errors.append(f"server/game_sdk/README.md 未导航到主题手册: {rel_repo_str(topic)}")
        if resolved not in skill_targets:
            errors.append(f".agents/skills/game-sdk/SKILL.md 未导航到主题手册: {rel_repo_str(topic)}")

    lua_files = sorted(GAME_SDK_ROOT.joinpath("src").rglob("*.lua"))
    for path in lua_files:
        resolved = path.resolve()
        if resolved not in readme_targets:
            errors.append(f"game_sdk README 未登记模块: {path.relative_to(GAME_SDK_ROOT).as_posix()}")
        if topic_docs and resolved not in topic_link_targets:
            errors.append(f"game_sdk docs/*.md 未登记模块: {path.relative_to(GAME_SDK_ROOT).as_posix()}")

    scanned = check_redlines(errors)
    compose_scanned = check_compose_redlines(errors)
    if errors:
        print(f"game_sdk 自检失败（共 {len(errors)} 项）：", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(
        f"game_sdk 自检通过：{len(topic_docs)} 份主题手册与 proto/README.md 均已接入 README 与 Skill，"
        f"覆盖全部 {len(lua_files)} 个游戏公共层模块，"
        f"扫描 {scanned} 个服务端源码文件与 {compose_scanned} 份 compose 编排"
        f"（socket.bind / getenv / http.websocket / http.httpc / @gate 隔离 / 玩家模块 / admin 端口隔离红线全部通过），"
        f"全部文档格式与链接有效。"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
