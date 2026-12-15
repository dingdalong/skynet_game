import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from check_game_sdk import check_no_line_refs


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


if __name__ == "__main__":
    unittest.main()
