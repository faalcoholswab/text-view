import io
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from tempfile import TemporaryDirectory

from scripts.lint_comments import iter_comment_spans, lint_source, main


class CommentSpanTests(unittest.TestCase):
    def test_span_contract_counts_a_nested_block_once(self):
        source = 'ø // line\r\n/* outer " /* inner // */ still outer */\r/// doc'
        spans = list(iter_comment_spans(source))
        self.assertEqual(
            [(span.start, span.end, span.kind, source[span.start:span.end]) for span in spans],
            [
                (2, 9, "line", "// line"),
                (11, 51, "block", '/* outer " /* inner // */ still outer */'),
                (52, 59, "line", "/// doc"),
            ],
        )

    def test_strings_hide_comment_delimiters_but_interpolation_exposes_code(self):
        source = r'''
let a = "https://example.test/\" // TODO: /*"
let b = #"/* text */ \(notAnExpression("// TODO:")) \#(f(/* first */ "//"))"#
let c = ##"""
    // HACK:
    "# and \#(notAnExpression(/* text */))
    \##(f("nested \(g(/* nested */))") // last in expression
    )
    """##
let d = """
    // FIXME:
    \"""
    \(f("// TODO:") /* multiline expression */)
    """
let e = "escaped \\(notAnExpression(/* text */))" // after
'''
        self.assertEqual(
            [source[span.start:span.end] for span in iter_comment_spans(source)],
            [
                "/* first */", "/* nested */", "// last in expression",
                "/* multiline expression */", "// after",
            ],
        )
        self.assertEqual(list(lint_source(source)), [])

    def test_extended_regex_hides_comment_delimiters(self):
        source = 'let r = ##/["] // /* /# /## // outside'
        self.assertEqual(
            [source[span.start:span.end] for span in iter_comment_spans(source)],
            ["// outside"],
        )


class CommentLintTests(unittest.TestCase):
    def test_reports_task_tags_with_or_without_descriptions(self):
        source = (
            "// TODO(#42): Replace the fallback.\r\n"
            "let n = 2 // FIXME: Handle expired entries.\r"
            "/// - HACK: Rework the layout.\n"
            "/** XXX */\n"
            "/* rationale /* TODO nested */ and /* FIXME: second */ */\n"
            "/* outer\n"
            "   /* inner\n"
            "    * HACK: temporary\n"
            "    */\n"
            "*/\n"
            'let value = "\\(f(/* XXX: Remove the default. */ 1))"\n'
            "// The parser uses a fallback. TODO: Retire it.\n"
            "/// - ToDo: Remove the deprecated overload.\n"
            "// /* TODO: Restore the missing test. */\n"
        )
        self.assertEqual(
            [(finding.line, finding.column, finding.code, finding.message.split()[1])
             for finding in lint_source(source)],
            [(1, 1, "E002", "TODO"), (2, 11, "E002", "FIXME"),
             (3, 1, "E002", "HACK"), (4, 1, "E002", "XXX"),
             (5, 14, "E002", "TODO"), (5, 36, "E002", "FIXME"),
             (8, 7, "E002", "HACK"), (11, 18, "E002", "XXX"),
             (12, 32, "E002", "TODO"), (13, 1, "E002", "TODO"),
             (14, 4, "E002", "TODO")],
        )

    def test_reports_commented_out_swift(self):
        source = (
            "    // let oldValue: Int = 1\n"
            "// private let limit = 5\n"
            "// @State private var isOpen = false\n"
            "// override func viewDidLoad() {\n"
            "// final class Adapter: NSObject {}\n"
            "/* return nil */\n"
            "/* Previous implementation:\n"
            " * try await store.save()\n"
            " */\n"
            "let result = /* return nil */ fallback\n"
        )
        self.assertEqual(
            [(finding.line, finding.column, finding.code) for finding in lint_source(source)],
            [(1, 5, "E003"), (2, 1, "E003"), (3, 1, "E003"), (4, 1, "E003"),
             (5, 1, "E003"), (6, 1, "E003"), (8, 4, "E003"), (10, 14, "E003")],
        )

    def test_preserves_meaningful_markers_docs_and_prose(self):
        source = """
// swift-tools-version:5.9
// ======
// The TODO marker is a literal in this format, as are `FIXME:` and "HACK:".
// TODOList is the name of the type.
// TODO-style labels are used in the fixtures.
// XXX-XXX-XXXX is the placeholder phone number.
// XXX.epub is a placeholder filename.
// `/* TODO: Illustrative input. */` shows a block tag.
// Use a minimum of --- three dashes in this format.
// let the actor own all writes
// let n = the number of pages, then divide.
// return the item if it exists.
// if a cancelled task can return early, discard the result.
// reset() is called only after flushing.
// reset() is called only after flushing (see deinit)
// min(a, b) and max(a, b)
/// let value = decodedValue()
/** MARK: */
// ```swift
// let example = 1
// TODO: An example, not an outstanding task.
// ```
/// ```swift
/// // FIXME: Illustrative input.
/// ```
/* Explanation:
 * ~~~swift
 * import Foundation
 * /* HACK: Another example. */
 * ~~~
 */
/** To show a block task marker, write `/* XXX: sample */`. */
let code = 1 // let m = 1 is an example, not a previous statement.
"""
        self.assertEqual(list(lint_source(source)), [])

    def test_reports_mark_dividers_only_in_swift_line_comments(self):
        source = '''// MARK: - Reader state
    //MARK:
let selected = true //\tMARK: Selection
let script = #"""
    // MARK: JavaScript, not a Swift section
    """#
/* An example: // MARK: */
/// Mentioning `// MARK:` is not a divider.
'''
        self.assertEqual(
            [(issue.line, issue.column, issue.code) for issue in lint_source(source)],
            [(1, 1, "ECOMMENT_MARK"), (2, 5, "ECOMMENT_MARK"), (3, 21, "ECOMMENT_MARK")],
        )

    def test_fence_does_not_suppress_a_separate_comment(self):
        source = "/// ```swift\n/// TODO: Example.\n// TODO: Real task.\n"
        self.assertEqual(
            [(finding.line, finding.code) for finding in lint_source(source)], [(3, "E002")],
        )

    def test_recognizes_commented_bindings_without_parsing_swift_expressions(self):
        statements = [
            "private let cache = NSCache<NSString, UIImage>()",
            "let offset = .zero", "let data = try Data(contentsOf: url)",
            "let page = await loader.page(at: 3)", "let first = items[0]",
            "let count = value?.count ?? 0", "let isEmpty = !items.isEmpty",
            "let width = isWide ? 2 : 1", "let task = Task { await load() }",
            r'print("debug: \(value)")',
        ]
        for statement in statements:
            with self.subTest(statement=statement):
                self.assertEqual([issue.code for issue in lint_source("// " + statement)], ["E003"])
        self.assertEqual([issue.code for issue in lint_source("// fixme: Remove fallback")], ["E002"])


class RepositoryLintTests(unittest.TestCase):
    def test_checks_repository_sources_and_skips_artifacts(self):
        sources = {
            Path("App", "Reader.swift"): "// TODO: Replace the fallback.\n",
            Path("Tests", "ReaderTest.swift"): "/// XXX: Replace the fixture.\n",
            Path("Packages", "Package.swift"): "// swift-tools-version:5.9\n",
            Path("Other", "GeneratedContentView.swift"): "// FIXME:\n",
            Path("Other", "NotGenerated.swift"): (
                "/// Generated from the EPUB spine.\nlet chapters = []\n// TODO:\n"
            ),
            Path("Other", "HeaderProse.swift"): "// Generated from the EPUB spine.\nlet chapters = []\n// TODO:\n",
            Path("Other", "Machine.swift"): "// License header.\n  // This file was generated by a tool.\n// TODO:\n",
            Path("Other", "GeneratedBanner.swift"): "/* Code generated by a tool. DO NOT EDIT. */\n// TODO:\n",
            Path("Other", "Machine.generated.swift"): "// TODO:\n",
            Path("build", "Build.swift"): "// TODO:\n",
            Path("App", ".build", "Build.swift"): "// TODO:\n",
            Path("DerivedData", "Build.swift"): "// TODO:\n",
            Path("Generated", "Build.swift"): "// TODO:\n",
        }

        stdout, stderr = io.StringIO(), io.StringIO()
        with TemporaryDirectory(dir=Path(__file__).resolve().parents[1]) as directory:
            root = Path(directory)
            for relative, source in sources.items():
                path = root / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(source, encoding="utf-8")
            (root / "Other" / "Alias.swift").symlink_to(root / "build" / "Build.swift")
            with redirect_stdout(stdout), redirect_stderr(stderr):
                self.assertEqual(main(root), 1)
        lines = stderr.getvalue().splitlines()
        self.assertEqual(
            [line.split(": E002")[0] for line in lines[:-1]],
            [
                f"{Path('App', 'Reader.swift')}:1:1",
                f"{Path('Other', 'GeneratedContentView.swift')}:1:1",
                f"{Path('Other', 'HeaderProse.swift')}:3:1",
                f"{Path('Other', 'NotGenerated.swift')}:3:1",
                f"{Path('Tests', 'ReaderTest.swift')}:1:1",
            ],
        )
        self.assertTrue(all(": E002 " in line for line in lines[:-1]))
        self.assertEqual(lines[-1], "Swift comment lint: 5 error(s) in 6 file(s) checked.")
        self.assertEqual(stdout.getvalue(), "")
