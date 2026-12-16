import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from scripts.validate_xcstrings import check_catalog


class LocalizationTests(unittest.TestCase):
    def test_korean_copy_cannot_replace_a_translation(self):
        def catalog(values):
            units = {lang: {"stringUnit": {"state": "translated", "value": value}}
                     for lang, value in zip(("ko", "en", "ja", "zh-Hans"), values)}
            return {"sourceLanguage": "ko", "strings": {"action": {"localizations": units}}}

        with TemporaryDirectory() as folder:
            path = Path(folder) / "Localizable.xcstrings"
            for values, expected in [
                (["열기", "Open", "開く", "打开"], True),
                (["PDF"] * 4, True),
                (["열기", "Open", "열기", "打开"], False),
            ]:
                with self.subTest(values=values):
                    path.write_text(json.dumps(catalog(values)), encoding="utf-8")
                    errors = []
                    check_catalog(path, errors)
                    self.assertEqual(not errors, expected, errors)
