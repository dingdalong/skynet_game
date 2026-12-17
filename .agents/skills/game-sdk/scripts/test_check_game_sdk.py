import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from check_game_sdk import check_lua_source_redlines, check_no_line_refs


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


if __name__ == "__main__":
    unittest.main()
