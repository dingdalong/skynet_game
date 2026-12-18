#!/usr/bin/env python3
"""Validate game_sdk docs coverage/links and server redlines."""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[4]
GAME_SDK_ROOT = REPO_ROOT / "server" / "game_sdk"
DOCS_DIR = GAME_SDK_ROOT / "docs"
README_DOC = GAME_SDK_ROOT / "README.md"
PROTO_README_DOC = REPO_ROOT / "proto" / "README.md"
DEPLOY_DIR = REPO_ROOT / "server" / "deploy"
DEPLOY_README_DOC = DEPLOY_DIR / "README.md"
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
CONFIG_ENV_ALLOWLIST = frozenset(
    {
        "AREA_ID",
        "SERVER_ID",
        "AUTH_SECRET_FILE",
        "ADMIN_SECRET_FILE",
        "HTTP_CLIENT_EGRESS_PROXY_URL",
    }
)
CONFIG_ENV_CALL_RE = re.compile(r"""\.(?:env|env_number|secret_file|cluster_peer)\s*\(\s*["']([^"']+)["']""")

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


def _normalize_kv_map(raw: object) -> dict[str, str]:
    if isinstance(raw, dict):
        return {str(k): "" if v is None else str(v) for k, v in raw.items()}
    if isinstance(raw, list):
        out: dict[str, str] = {}
        for item in raw:
            if isinstance(item, str) and "=" in item:
                k, v = item.split("=", 1)
                out[k] = v
        return out
    return {}


def check_rendered_compose_json(
    source_label: str,
    cfg: dict,
    errors: list[str],
    *,
    allow_gm_port: bool = False,
    is_prod: bool = False,
    deploy_dir: Path = DEPLOY_DIR,
) -> None:
    """校验 docker compose config --format json 渲染后的最终端口、配置与网络红线。"""
    services = cfg.get("services") or {}
    if not isinstance(services, dict):
        errors.append(f"{source_label}: services 必须是对象")
        return

    config_dir = deploy_dir / "config"
    for svc_name, svc in services.items():
        if not isinstance(svc, dict):
            continue
        labels = _normalize_kv_map(svc.get("labels"))
        metrics_port_raw = labels.get("skynet.metrics.port")
        metrics_port_int: int | None = None
        if metrics_port_raw is not None:
            metrics_port_str = metrics_port_raw.strip()
            if not metrics_port_str.isdigit():
                errors.append(
                    f"{source_label} service={svc_name}: skynet.metrics.port 须为数字端口，当前={metrics_port_raw!r}"
                )
            else:
                metrics_port_int = int(metrics_port_str)
            if svc.get("network_mode") == "host":
                errors.append(
                    f"{source_label} service={svc_name}: 禁止带 skynet.metrics.port 的服务使用 network_mode: host"
                )

        env_map = _normalize_kv_map(svc.get("environment"))
        cfg_override = env_map.get("SKYNET_CFG_OVERRIDE", "").strip()
        if cfg_override:
            cfg_name = Path(cfg_override).name
            if is_prod and cfg_name == "dev.lua":
                errors.append(f"{source_label} service={svc_name}: 生产环境禁止加载 dev.lua")
            elif config_dir.is_dir() and not (config_dir / cfg_name).is_file():
                errors.append(f"{source_label} service={svc_name}: SKYNET_CFG_OVERRIDE 缺少文件 {cfg_name}")

        for port_entry in svc.get("ports") or []:
            if not isinstance(port_entry, dict):
                continue
            target_raw = port_entry.get("target")
            if target_raw is None:
                continue
            target = int(target_raw)
            host_ip = str(port_entry.get("host_ip") or "").strip()
            if target == 19201 or (svc_name == "gate" and metrics_port_int is not None and target == metrics_port_int):
                errors.append(
                    f"{source_label} service={svc_name}: 严禁将 gate admin 端口 ({target}) 映射到宿主机"
                )
            elif target == 19202 or (metrics_port_int is not None and target == metrics_port_int):
                if not allow_gm_port or svc_name != "game" or host_ip in ("", "0.0.0.0", "::", "*"):
                    errors.append(
                        f"{source_label} service={svc_name}: admin 端口 ({target}) 仅允许带 gm-port.yaml 的 game 服务绑定具体内网 IP 映射，当前 host_ip={host_ip!r}"
                    )


def check_config_env_allowlist(rel_repo: str, raw_text: str, errors: list[str]) -> None:
    """校验配置层仅读取白名单内的环境变量（ID、地址与密码文件路径）。"""
    raw_lines = raw_text.splitlines()
    code_text = strip_lua_comments(raw_text)
    for match in CONFIG_ENV_CALL_RE.finditer(code_text):
        env_name = match.group(1)
        if env_name not in CONFIG_ENV_ALLOWLIST:
            lineno = code_text.count("\n", 0, match.start()) + 1
            raw_line = raw_lines[lineno - 1].strip() if lineno - 1 < len(raw_lines) else ""
            errors.append(
                f"配置层禁止新增白名单外环境变量 {env_name!r}（仅允许 ID、地址与密码文件路径）: {rel_repo}:{lineno}: {raw_line}"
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

    config_files = [GAME_SDK_ROOT / "src" / "lualib" / "game" / "config.lua"]
    for node in GAME_NODES:
        cfg_dir = REPO_ROOT / "server" / node / "etc" / "cfg"
        if cfg_dir.is_dir():
            config_files.extend(sorted(cfg_dir.glob("*.lua")))
    for cfg_file in config_files:
        if not cfg_file.is_file():
            continue
        rel_repo = rel_repo_str(cfg_file)
        if not rel_repo.startswith(("server/game_sdk/src/", "server/gate/src/", "server/game/src/")):
            scanned += 1
        check_config_env_allowlist(rel_repo, cfg_file.read_text(encoding="utf-8"), errors)
    return scanned


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="game_sdk 契约文档与红线自检")
    parser.add_argument(
        "--check-compose-json",
        metavar="LABEL",
        help="从 stdin 读取 docker compose config --format json 输出并校验端口/配置/网络红线",
    )
    parser.add_argument("--allow-gm-port", action="store_true", help="允许 game 经 gm-port.yaml 绑定内网 IP 映射 19202")
    parser.add_argument("--prod", action="store_true", help="按生产环境校验，禁止加载 dev.lua")
    args = parser.parse_args(argv)
    if args.check_compose_json:
        errors: list[str] = []
        try:
            cfg = json.load(sys.stdin)
        except json.JSONDecodeError as exc:
            print(f"{args.check_compose_json}: 无法解析 Compose JSON: {exc}", file=sys.stderr)
            return 1
        check_rendered_compose_json(
            args.check_compose_json,
            cfg,
            errors,
            allow_gm_port=args.allow_gm_port,
            is_prod=args.prod,
        )
        if errors:
            for err in errors:
                print(err, file=sys.stderr)
            return 1
        return 0

    errors = []
    anchor_cache: dict[Path, set[str]] = {}

    required_docs = (
        README_DOC,
        SKILL_DOC,
        PROTO_README_DOC,
        DEPLOY_README_DOC,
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

    for doc in (REPO_ROOT / "AGENTS.md", REPO_ROOT / "README.md", DEPLOY_README_DOC):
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
    if errors:
        print(f"game_sdk 自检失败（共 {len(errors)} 项）：", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(
        f"game_sdk 自检通过：{len(topic_docs)} 份主题手册与 proto/README.md 均已接入 README 与 Skill，"
        f"覆盖全部 {len(lua_files)} 个游戏公共层模块，"
        f"扫描 {scanned} 个服务端源码文件（红线全部通过），"
        f"全部文档格式与链接有效。"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
