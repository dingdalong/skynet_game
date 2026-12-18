import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from check_game_sdk import (
    check_config_env_allowlist,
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
    def test_rendered_compose_json_redlines(self):
        good_cfg = {
            "services": {
                "game": {
                    "environment": {"SKYNET_CFG_OVERRIDE": "/opt/skynet/server/deploy/config/prod.lua"},
                    "labels": {"skynet.metrics.port": "19202"},
                    "ports": [{"host_ip": "10.0.0.4", "published": "19301", "target": 19202}],
                },
                "gate": {
                    "environment": {"SKYNET_CFG_OVERRIDE": "/opt/skynet/server/deploy/config/prod.lua"},
                    "labels": {"skynet.metrics.port": "19201"},
                    "ports": [{"host_ip": "10.0.0.4", "published": "19101", "target": 19100}],
                },
            }
        }
        errors: list[str] = []
        check_rendered_compose_json("prod-ok", good_cfg, errors, allow_gm_port=True, is_prod=True)
        self.assertEqual(errors, [])

        bad_cases = [
            (
                {"services": {"gate": {"labels": {"skynet.metrics.port": "19201"}, "ports": [{"host_ip": "127.0.0.1", "published": "19201", "target": 19201}]}}},
                {"allow_gm_port": True},
                "19201",
            ),
            (
                {"services": {"game": {"labels": {"skynet.metrics.port": "19202"}, "ports": [{"host_ip": "10.0.0.4", "published": "19301", "target": 19202}]}}},
                {"allow_gm_port": False},
                "gm-port.yaml",
            ),
            (
                {"services": {"game": {"labels": {"skynet.metrics.port": "19202"}, "ports": [{"host_ip": "", "published": "19301", "target": 19202}]}}},
                {"allow_gm_port": True},
                "host_ip",
            ),
            (
                {"services": {"game": {"labels": {"skynet.metrics.port": "19202"}, "ports": [{"host_ip": "0.0.0.0", "published": "19301", "target": 19202}]}}},
                {"allow_gm_port": True},
                "host_ip",
            ),
            (
                {"services": {"game": {"network_mode": "host", "labels": {"skynet.metrics.port": "19202"}}}},
                {"allow_gm_port": True},
                "network_mode: host",
            ),
            (
                {"services": {"game": {"environment": {"SKYNET_CFG_OVERRIDE": "/opt/skynet/server/deploy/config/dev.lua"}}}},
                {"is_prod": True},
                "dev.lua",
            ),
        ]
        for cfg, kwargs, keyword in bad_cases:
            with self.subTest(keyword=keyword, cfg=cfg):
                errs: list[str] = []
                check_rendered_compose_json("bad", cfg, errs, **kwargs)
                self.assertEqual(len(errs), 1)
                self.assertIn(keyword, errs[0])


class ConfigEnvAllowlistTests(unittest.TestCase):
    def test_config_env_allowlist(self):
        ok_code = """
local a = Loader.env("AREA_ID")
local auth = Loader.secret_file("AUTH_SECRET_FILE", { field = "auth.secret" })
-- Loader.env("GAME_ENV")
"""
        errs: list[str] = []
        check_config_env_allowlist("server/game_sdk/src/lualib/game/config.lua", ok_code, errs)
        self.assertEqual(errs, [])

        for code, keyword in (
            ('local x = Loader.env("GAME_ENV")\n', "GAME_ENV"),
            ('local x = loader.env_number("GAME_MAX_ONLINE")\n', "GAME_MAX_ONLINE"),
            ('local x = loader.secret_file("OTHER_SECRET")\n', "OTHER_SECRET"),
            ('local x = loader.cluster_peer("GATE_ADDR")\n', "GATE_ADDR"),
        ):
            with self.subTest(code=code):
                bad_errs: list[str] = []
                check_config_env_allowlist("server/game/etc/cfg/schema.lua", code, bad_errs)
                self.assertEqual(len(bad_errs), 1)
                self.assertIn(keyword, bad_errs[0])


if __name__ == "__main__":
    unittest.main()
