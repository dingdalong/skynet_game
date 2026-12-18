import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from check_game_sdk import (
    check_deploy_redlines,
    check_lua_source_redlines,
    check_no_line_refs,
    check_rendered_compose_json,
)


class LineReferenceTests(unittest.TestCase):
    def check_text(self, text: str) -> list[str]:
        with TemporaryDirectory() as directory:
            doc = Path(directory) / "guide.md"
            doc.write_text(text, encoding="utf-8")
            errors = []
            check_no_line_refs(doc, errors)
            return errors

    def test_reject_source_line_numbers(self):
        for text in (
            "见 foo.lua:123处",
            "见 foo.lua#L123的说明",
            "`foo.lua:123`",
            "[协议](../proto/system.proto#L12-L18)",
            "[源码](https://example.org/src/main.c#L42)",
            "main.h#L22C4",
            "run.sh:20，见下文",
            "check.py:10:2",
            "server/makefile#L12",
            "Dockerfile:20",
        ):
            with self.subTest(text=text):
                self.assertEqual(len(self.check_text(text)), 1)

    def test_allow_semantic_anchors_and_examples(self):
        for text in (
            '[分级](#L1)\n<a id="L1"></a>',
            "[分级](guide.md#L1)",
            "[登录](auth.lua)",
            "[符号](auth.lua#sign_hmac)",
            "localhost:19100",
            "```text\nfoo.lua:123\n```",
        ):
            with self.subTest(text=text):
                self.assertEqual(self.check_text(text), [])


class PlayerModuleRedlineTests(unittest.TestCase):
    def test_reject_manual_mark_dirty_in_player_module(self):
        for code in (
            "function M:add()\n    self:mark_dirty()\nend\n",
            "function M:add()\n    self.player:mark_dirty('bag')\nend\n",
            "local function f(m)\n    m.mark_dirty(m)\nend\n",
        ):
            with self.subTest(code=code):
                errors: list[str] = []
                check_lua_source_redlines("server/game/src/lualib/player/modules/bag.lua", code, errors)
                self.assertEqual(len(errors), 1)
                self.assertIn("mark_dirty()", errors[0])

    def test_allow_mark_dirty_in_comments_or_non_player_module(self):
        errors: list[str] = []
        check_lua_source_redlines(
            "server/game/src/lualib/player/modules/bag.lua",
            "-- 无需手动调用 self:mark_dirty()\nlocal x = 1\n",
            errors,
        )
        self.assertEqual(errors, [])

        check_lua_source_redlines(
            "server/game/src/lualib/player/helper.lua",
            "function H:touch()\n    self:mark_dirty()\nend\n",
            errors,
        )
        self.assertEqual(errors, [])

    def test_reject_orm_clear_dirty_and_commit_mongo_in_player_module(self):
        for code in (
            "function M:reset()\n    orm.clear_dirty(self.data)\nend\n",
            "function M:save_now()\n    orm.commit_mongo(self.data)\nend\n",
        ):
            with self.subTest(code=code):
                errors: list[str] = []
                check_lua_source_redlines("server/game/src/lualib/player/modules/bag.lua", code, errors)
                self.assertEqual(len(errors), 1)
                self.assertIn("orm.clear_dirty / orm.commit_mongo", errors[0])

    def test_allow_orm_internal_calls_in_framework_or_comments(self):
        errors: list[str] = []
        check_lua_source_redlines(
            "server/game/src/lualib/player/modules/bag.lua",
            "-- 禁止 orm.clear_dirty(self.data) 与 orm.commit_mongo(self.data)\nlocal x = 1\n",
            errors,
        )
        self.assertEqual(errors, [])

        check_lua_source_redlines(
            "server/game/src/lualib/player/player.lua",
            "orm.clear_dirty(self.data)\norm.commit_mongo(self.data)\n",
            errors,
        )
        self.assertEqual(errors, [])


class DeployRedlineTests(unittest.TestCase):
    def _run(self, stacks: dict[str, str], envs: dict[str, str] | None = None) -> list[str]:
        with TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "stacks").mkdir()
            (root / "envs").mkdir()
            for name, content in stacks.items():
                (root / "stacks" / name).write_text(content, encoding="utf-8")
            for name, content in (envs or {}).items():
                (root / "envs" / name).write_text(content, encoding="utf-8")
            errors: list[str] = []
            check_deploy_redlines(root, errors)
            return errors

    def test_allow_valid_gm_port_and_game_stack(self):
        errors = self._run(
            {
                "game.yaml": (
                    "services:\n"
                    "  game:\n"
                    "    environment:\n"
                    "      GAME_ADMIN_PORT: '19202'\n"
                    "    labels:\n"
                    "      skynet.metrics.port: '19202'\n"
                    "  gate:\n"
                    "    environment:\n"
                    "      GATE_ADMIN_PORT: '19201'\n"
                    "    ports:\n"
                    "      - '${GATE_WS_BIND_HOST:-127.0.0.1}:191${PORT_FIX:-00}:19100'\n"
                ),
                "gm-port.yaml": (
                    "services:\n"
                    "  game:\n"
                    "    ports:\n"
                    "      - '${GM_BIND_HOST:?缺少 GM_BIND_HOST}:193${PORT_FIX:-00}:19202'\n"
                ),
            },
            {
                "dev.env": "GM_BIND_HOST=${GM_BIND_HOST:-10.0.0.10}\n",
                "prod.env": "GM_BIND_HOST=${GM_BIND_HOST:?缺少 GM_BIND_HOST}\n",
            },
        )
        self.assertEqual(errors, [])

    def test_reject_admin_port_leaks_and_host_network(self):
        cases = [
            (
                {"game.yaml": "services:\n  gate:\n    ports:\n      - '127.0.0.1:19201:19201'\n"},
                {},
                "19201",
            ),
            (
                {"game.yaml": "services:\n  game:\n    ports:\n      - '10.0.0.1:19300:19202'\n"},
                {},
                "gm-port.yaml",
            ),
            (
                {"gm-port.yaml": "services:\n  game:\n    ports:\n      - '0.0.0.0:19300:19202'\n"},
                {},
                "GM_BIND_HOST",
            ),
            (
                {"gm-port.yaml": "services:\n  game:\n    ports:\n      - '${GM_BIND_HOST:-0.0.0.0}:19300:19202'\n"},
                {},
                "GM_BIND_HOST",
            ),
            (
                {"gm-port.yaml": "services:\n  gate:\n    ports:\n      - '${GM_BIND_HOST}:19301:19201'\n"},
                {},
                "19201",
            ),
            (
                {"game.yaml": "services:\n  game:\n    network_mode: host\n"},
                {},
                "network_mode: host",
            ),
            (
                {},
                {"prod.env": "GM_BIND_HOST=0.0.0.0\n"},
                "GM_BIND_HOST",
            ),
            (
                {},
                {"dev.env": "GM_BIND_HOST=${GM_BIND_HOST:-0.0.0.0}\n"},
                "GM_BIND_HOST",
            ),
            # 零缩进 YAML 列表、跨行数组、.yml 后缀、空默认值与错挂服务名均须拦截
            (
                {"game.yaml": "services:\n  gate:\n    ports:\n    - '0.0.0.0:19201:19201'\n"},
                {},
                "19201",
            ),
            (
                {"game.yml": "services:\n  gate:\n    ports:\n      - '127.0.0.1:19201:19201'\n"},
                {},
                "19201",
            ),
            (
                {"game.yaml": "services:\n  gate:\n    ports: [\n      '0.0.0.0:19201:19201'\n    ]\n"},
                {},
                "19201",
            ),
            (
                {"gm-port.yaml": "services:\n  game:\n    ports:\n      - '${GM_BIND_HOST:-}:19300:19202'\n"},
                {},
                "GM_BIND_HOST",
            ),
            (
                {"gm-port.yaml": "services:\n  gate:\n    ports:\n      - '${GM_BIND_HOST}:19300:19202'\n"},
                {},
                "game 服务",
            ),
            (
                {},
                {"prod.env": "GM_BIND_HOST=${GM_BIND_HOST:-}\n"},
                "GM_BIND_HOST",
            ),
            (
                {},
                {"prod.env": "GAME_CONFIG=dev\n"},
                "GAME_CONFIG=dev",
            ),
        ]
        for stacks, envs, keyword in cases:
            with self.subTest(keyword=keyword, stacks=stacks, envs=envs):
                errors = self._run(stacks, envs)
                self.assertEqual(len(errors), 1)
                self.assertIn(keyword, errors[0])

    def test_rendered_compose_json_redlines(self):
        good_cfg = {
            "services": {
                "game": {
                    "labels": {"skynet.metrics.port": "19202"},
                    "ports": [{"host_ip": "10.0.0.4", "published": "19301", "target": 19202}],
                },
                "gate": {
                    "labels": {"skynet.metrics.port": "19201"},
                    "ports": [{"host_ip": "10.0.0.4", "published": "19101", "target": 19100}],
                },
            }
        }
        errors: list[str] = []
        check_rendered_compose_json("prod-ok", good_cfg, errors)
        self.assertEqual(errors, [])

        bad_cases = [
            (
                {
                    "services": {
                        "gate": {
                            "labels": {"skynet.metrics.port": "19201"},
                            "ports": [{"host_ip": "127.0.0.1", "published": "19201", "target": 19201}],
                        }
                    }
                },
                "19201",
            ),
            (
                {
                    "services": {
                        "game": {
                            "labels": {"skynet.metrics.port": "19202"},
                            "ports": [{"host_ip": "", "published": "19301", "target": 19202}],
                        }
                    }
                },
                "host_ip",
            ),
            (
                {
                    "services": {
                        "game": {
                            "labels": {"skynet.metrics.port": "19202"},
                            "ports": [{"host_ip": "0.0.0.0", "published": "19301", "target": 19202}],
                        }
                    }
                },
                "host_ip",
            ),
            (
                {
                    "services": {
                        "game": {
                            "network_mode": "host",
                            "labels": {"skynet.metrics.port": "19202"},
                        }
                    }
                },
                "network_mode: host",
            ),
        ]
        for cfg, keyword in bad_cases:
            with self.subTest(keyword=keyword, cfg=cfg):
                errs: list[str] = []
                check_rendered_compose_json("bad", cfg, errs)
                self.assertEqual(len(errs), 1)
                self.assertIn(keyword, errs[0])


if __name__ == "__main__":
    unittest.main()
