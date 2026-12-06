from contextlib import redirect_stderr
from io import StringIO
from pathlib import Path
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from scripts import verify_swift_token_invariance as verifier


class SwiftTokenInvarianceTests(unittest.TestCase):
    def setUp(self):
        worktree = Path(__file__).resolve().parents[1]
        temp = tempfile.TemporaryDirectory(dir=worktree)
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def write(self, path, source):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(source.encode("utf-8"))

    def set_head(self, *paths):
        self.head = {path: (self.root / path).read_bytes() for path in paths}

    def verify(self):
        stdout, stderr = StringIO(), StringIO()

        def run_docker(command, **kwargs):
            result = subprocess.run(command, capture_output=True, **kwargs)
            stdout.write(result.stdout.decode("utf-8"))
            stderr.write(result.stderr.decode("utf-8"))
            return result

        with (
            patch.object(verifier, "head_files", return_value={Path(path): path for path in self.head}),
            patch.object(verifier, "git", side_effect=lambda *args, cwd: self.head[args[-1]]),
            patch.object(verifier, "subprocess", SimpleNamespace(run=run_docker)),
            redirect_stderr(stderr),
        ):
            status = verifier.verify(self.root)
        return SimpleNamespace(returncode=status, stdout=stdout.getvalue(), stderr=stderr.getvalue())

    def test_trivia_changes_pass_including_inside_interpolation(self):
        self.write("App/Example.swift", r'''let s = #"/* text */ \#(f("nested\(a + b)"))"#
let t = #"""
    // literal text
    """#
''')
        self.write("WatchApp/Empty.swift", "")
        self.write(
            "Extensions/Example.swift",
            "let x = a/* left */+/* right */b // end\nlet y = f(a, b)\nlet z = f<Int>(1)\n",
        )
        self.set_head("App/Example.swift", "WatchApp/Empty.swift", "Extensions/Example.swift")
        self.write("App/Example.swift", r'''// New heading
let s =  #"/* text */ \#(f("nested\(a /* outer /* nested */ comment */ + b)"))"#
let t = #"""
    // literal text
    """#
''')
        self.write("WatchApp/Empty.swift", "// Still no tokens.\n")
        self.write("Extensions/Example.swift", "let x = a + b\nlet y = f(\n    a,\n    b\n)\nlet z = f < Int > (1)\n")

        result = self.verify()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("in 3 files", result.stdout)

    def test_token_changes_fail_in_each_changed_file(self):
        cases = {
            "App/Boundary.swift": ("let a: Array<Array<Int> > = []", "let a: Array<Array<Int>> = []"),
            "App/Operator.swift": ("let a = x + y", "let a = x+ y"),
            "WatchApp/String.swift": ('let a = "/* keep */"', 'let a = "/*keep*/"'),
            "WatchApp/Unicode.swift": ('let a = "café"', 'let a = "cafe\u0301"'),
            "WatchApp/Continuation.swift": ('let s = """\n  x\\\n  y\n  """', 'let s = """\n  x\n  y\n  """'),
            "Extensions/Interpolation.swift": (
                r'''let a = #"\#(f("nested\(x + y)"))"#''',
                r'''let a = #"\#(f("nested\(x - y)"))"#''',
            ),
            "Extensions/Regex.swift": ("let a = #/a b/#", "let a = #/ab/#"),
        }
        for path, (head, _) in cases.items():
            self.write(path, head + "\n")
        self.set_head(*cases)
        for path, (_, worktree) in cases.items():
            self.write(path, worktree + "\n")

        result = self.verify()
        self.assertEqual(result.returncode, 1, result.stderr)
        for path in cases:
            with self.subTest(path=path):
                self.assertIn(f"{path}: token ", result.stderr)
        self.assertIn("binaryOperator", result.stderr)
        self.assertIn("postfixOperator", result.stderr)

    def test_parse_changes_fail_even_when_raw_tokens_match(self):
        cases = {
            "App/Subscript.swift": ("let b = a // note\n[0]", "let b = a [0]"),
            "WatchApp/Call.swift": ("let c = g\n(1)", "let c = g(1)"),
            "Extensions/Generic.swift": ("let d = f<Int>(1)", "let d = f < Int >\n(1)"),
        }
        for path, (head, _) in cases.items():
            self.write(path, head + "\n")
        self.set_head(*cases)
        for path, (_, worktree) in cases.items():
            self.write(path, worktree + "\n")

        result = self.verify()
        self.assertEqual(result.returncode, 1, result.stderr)
        for path in cases:
            with self.subTest(path=path):
                self.assertIn(f"{path}: syntax shape differs", result.stderr)

    def test_renamed_and_ignored_swift_files_change_the_file_set(self):
        self.write(".gitignore", "Ignored.swift\n")
        self.write("WatchApp/Old.swift", "let old = 0\n")
        self.set_head("WatchApp/Old.swift")
        (self.root / "WatchApp/Old.swift").rename(self.root / "WatchApp/Renamed.swift")
        self.write("Extensions/Ignored.swift", "let ignored = 0\n")

        result = self.verify()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("Added Swift file: WatchApp/Renamed.swift", result.stderr)
        self.assertIn("Missing Swift file: WatchApp/Old.swift", result.stderr)
        self.assertIn("Added Swift file: Extensions/Ignored.swift", result.stderr)


if __name__ == "__main__":
    unittest.main()
