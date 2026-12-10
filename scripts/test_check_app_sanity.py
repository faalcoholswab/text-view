import io
import json
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from tempfile import TemporaryDirectory
from textwrap import dedent

from scripts.check_app_sanity import check_file, check_project_contract, main, strip_comments_and_strings


class TemporaryProjectTest(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def write(self, relative, text):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(dedent(text).lstrip("\n"), encoding="utf-8")
        return path

    def diagnostics(self, source):
        path = self.write("App/Example.swift", source)
        issues = check_file(path, self.root)
        return [
            (int(location.rsplit(":", 1)[1]), message.split()[0])
            for location, message in (issue.split(": ", 1) for issue in issues)
        ]

    def run_cli(self, *argv):
        output = io.StringIO()
        with redirect_stdout(output):
            status = main(list(argv), root=self.root)
        return status, output.getvalue()


class SwiftSanityTests(TemporaryProjectTest):
    def test_nested_comments_preserve_lines_and_hide_fake_imports(self):
        source = """/* outer /* close inner */ MeshGradient() // still outer
        /* import PDFKit */ }
        */
        let page: PDFPage? = nil /* outer /* inner */ tail */
        """
        self.assertEqual([line.strip() for line in strip_comments_and_strings(source)[:4]], [
            "", "", "", "let page: PDFPage? = nil",
        ])
        self.assertEqual(self.diagnostics(source), [(4, "E_MISSING_IMPORT")])

    def test_raw_multiline_strings_preserve_following_code(self):
        self.assertEqual(self.diagnostics(r'''
            let url = "https://example.invalid/\" /* string contents */"
            let single = #"""
            // MeshGradient() and /* braces }
            """#
            let multiple = ##"""
            """#
            #if compiler(>=6.2)
            MeshGradient()
            \#(literal.koreanName) \##(render(")"))
            """##
            MeshGradient()
            '''), [(11, "E_IOS18_API")])

    def test_available_declarations_cover_members_signatures_and_macros(self):
        self.assertEqual(self.diagnostics("""
            @available(macOS 15, iOS 18.0, *)
            private struct Feature {
                func render() { MeshGradient() }
            }
            @available(iOS, introduced: 18.0)
            private let affinity: TextSelectionAffinity? = nil
            @Entry
            @available(iOS 18, *)
            var item = 0
            struct Elsewhere { func render() { MeshGradient() } }
            @available(macOS 18, *) func macOnly() { MeshGradient() }
            @available(iOS 17.9, *) func older() { MeshGradient() }
            @available(iOS 18, *) func first() { MeshGradient() }; func second() { MeshGradient() }
            """), [(line, "E_IOS18_API") for line in (10, 11, 12, 13)])

    def test_if_available_only_covers_true_branch_and_later_conditions(self):
        self.assertEqual(self.diagnostics("""
            func render() {
                if #available(
                    iOS 18.0, *
                ), let shape = MeshGradient() {
                    if enabled { MeshGradient() } else { MeshGradient() }
                } else if #available(iOS 17.5, *) { MeshGradient() }
                else { MeshGradient() }
                MeshGradient()
            }
            """), [(line, "E_IOS18_API") for line in (6, 7, 8)])

    def test_guard_exits_cover_the_remainder_of_the_enclosing_scope(self):
        for terminal in ("return", "throw Failure.unavailable", "continue", "break", 'Swift.fatalError("Unavailable")'):
            with self.subTest(terminal=terminal):
                self.assertEqual(self.diagnostics(f"""
                    func render() throws {{
                        for _ in elements {{
                            guard #available(iOS 18, *) else {{
                                MeshGradient()
                                log()
                                {terminal}
                            }}
                            MeshGradient()
                        }}
                        MeshGradient()
                    }}
                    MeshGradient()
                    """), [(line, "E_IOS18_API") for line in (4, 10, 12)])

    def test_guard_cannot_leak_past_conditional_compilation_or_a_switch_case(self):
        self.assertEqual(self.diagnostics("""
            func render() {
                #if DEBUG
                guard #available(iOS 18, *) else { return }
                MeshGradient()
                #endif
                MeshGradient()
                switch mode {
                case .high:
                    guard #available(iOS 18, *) else { break }
                    MeshGradient()
                default:
                    MeshGradient()
                }
            }
            """), [(6, "E_IOS18_API"), (12, "E_IOS18_API")])

    def test_return_in_a_nested_closure_does_not_exit_the_guard(self):
        self.assertEqual(self.diagnostics("""
            func render() {
                guard #available(iOS 18, *) else { log { return }; log() }
                MeshGradient()
            }
            """), [(3, "E_IOS18_API")])

    def test_ambiguous_and_older_apis_are_left_alone(self):
        self.assertEqual(self.diagnostics("""
            Tab("Example", value: 0)
            ContentTransition.numericText()
            view.buttonStyle(.glassBadge)
            struct MeshGradient {}
            let custom = MeshGradient()
            """), [])

    def test_ios26_runtime_availability_does_not_supply_the_sdk(self):
        self.assertEqual(self.diagnostics("""
            if #available(iOS 26, *) {
                view.glassEffect()
                view.buttonStyle(.glass)
                let task: BGContinuedProcessingTask?
            }
            """), [(line, "E_XCODE164_SDK_API") for line in (2, 3, 4)])

    def test_ios26_apis_require_compiler_and_runtime_guards(self):
        self.assertEqual(self.diagnostics("""
            #if compiler(>=6.2) && os(iOS)
            if #available(iOS 26, *) {
                view.glassEffect()
                view.buttonStyle(.glass)
            }
            if #available(iOS 18, *) { view.glassEffect() }
            #else
            if #available(iOS 26, *) { view.buttonStyle(.glass) }
            #endif
            """), [(6, "E_IOS26_API"), (8, "E_XCODE164_SDK_API")])
        for condition in ("compiler(>=6.1)", "swift(>=6.2)", "compiler(>=6.2) || DEBUG"):
            with self.subTest(condition=condition):
                self.assertEqual(self.diagnostics(f"""
                    #if {condition}
                    if #available(iOS 26, *) {{ view.glassEffect() }}
                    #endif
                    """), [(2, "E_XCODE164_SDK_API")])

    def test_attributed_and_selective_imports_only_cover_imported_symbols(self):
        self.assertEqual(self.diagnostics("""
            @preconcurrency import WatchConnectivity
            @_exported import CloudKit
            import class PDFKit.PDFDocument
            let paper: PDFDocument?
            let session: WCSession?
            let database: CKDatabase?
            let page: PDFKit.PDFPage?
            """), [(7, "E_MISSING_IMPORT")])

    def test_core_graphics_accepts_each_transitive_provider(self):
        types = "CGPoint CGSize CGRect CGFloat CGContext CGImage CGAffineTransform".split()
        usages = "".join(f"let value{index}: {name}?\n" for index, name in enumerate(types))
        self.assertEqual(self.diagnostics(usages), [(1, "E_MISSING_IMPORT")])
        for framework in ("CoreGraphics", "UIKit", "SwiftUI", "PDFKit", "CoreImage", "ImageIO", "WebKit"):
            with self.subTest(framework=framework):
                self.assertEqual(self.diagnostics(f"import {framework}\n{usages}"), [])

    def test_new_frameworks_require_imports(self):
        examples = {
            "AVFoundation": "AVSpeechUtterance",
            "MediaPlayer": "MPRemoteCommandCenter",
            "WidgetKit": "TimelineProvider",
            "UniformTypeIdentifiers": "UTType",
            "LocalAuthentication": "LAContext",
            "CryptoKit": "SymmetricKey",
        }
        for framework, name in examples.items():
            with self.subTest(framework=framework):
                usage = f"let value: {name}?\n"
                self.assertEqual(self.diagnostics(usage), [(1, "E_MISSING_IMPORT")])
                self.assertEqual(self.diagnostics(f"import {framework}\n{usage}"), [])

    def test_imports_must_cover_the_reference_configuration(self):
        self.assertEqual(self.diagnostics("""
            #if DEBUG
            import PDFKit
            let debugOnly: PDFDocument?
            #endif
            #if os(watchOS)
            import WidgetKit
            #endif
            let page: PDFDocument?
            #if os(watchOS) && DEBUG
            let watchCenter: WidgetCenter?
            #endif
            #if os(iOS)
            let phoneCenter: WidgetCenter?
            #endif
            """), [(8, "E_MISSING_IMPORT"), (13, "E_MISSING_IMPORT")])

    def test_local_type_shadows_apply_only_in_scope_and_to_unqualified_references(self):
        self.assertEqual(self.diagnostics("""
            struct PDFDocument {}
            func render() {
                struct CGSize {}
                let size: CGSize?
                let document: PDFDocument?
            }
            let apple: PDFKit.PDFDocument?
            let size: CGSize?
            """), [(7, "E_MISSING_IMPORT"), (8, "E_MISSING_IMPORT")])

    def test_korean_name_in_ui_arguments_and_localized_interpolation(self):
        source = r'''
            Text(option.koreanName)
            Text(
                verbatim: option.koreanName
            )
            view.navigationTitle(option.koreanName)
            view.accessibilityLabel(Text("\(option.koreanName)"))
            view.accessibilityValue(#"value: \#(option.koreanName)"#)
            Label(option.koreanName, systemImage: "person")
            String(localized: """
                \(option.koreanName) \(other.koreanName)
                """)
            let title: LocalizedStringKey = "\((option.koreanName))"
            '''
        self.assertEqual(self.diagnostics(source), [
            (line, "E_KOREAN_NAME_UI") for line in (1, 3, 5, 6, 7, 8, 10, 12)
        ])

    def test_korean_name_ignores_non_ui_uses_and_literal_text(self):
        self.assertEqual(self.diagnostics(r'''
            let storedName = option.koreanName
            let summary = "\(option.koreanName)"
            print(option.koreanName)
            Text("literal .koreanName")
            Text("\(describe("option.koreanName"))")
            Text(#"literal \(option.koreanName)"#)
            Text("\\(option.koreanName)")
            String("ignored \(option.koreanName)")
            String(localized: "title", comment: "\(option.koreanName)")
            /* Text(option.koreanName) */
            '''), [])

    def test_korean_name_cli_flags_and_issue_count(self):
        self.write("App/Example.swift", "Text(option.koreanName)\n")
        status, output = self.run_cli("--no-check-korean-name", "App/Example.swift")
        self.assertEqual(status, 0, output)
        self.assertNotIn("Korean name UI", output)
        self.assertNotIn("E_KOREAN_NAME_UI", output)
        status, output = self.run_cli("--check-korean-name", "App/Example.swift")
        self.assertEqual(status, 1, output)
        self.assertIn("App/Example.swift:1: E_KOREAN_NAME_UI", output)
        self.assertIn("Korean name UI: 1 issue(s).", output)
        self.write("App/Example.swift", 'Text("Localized")\n')
        status, output = self.run_cli("--check-korean-name", "App/Example.swift")
        self.assertEqual(status, 0, output)
        self.assertIn("Korean name UI: 0 issue(s).", output)


class ProjectContractTests(TemporaryProjectTest):
    project = dedent("""
        options:
          deploymentTarget:
            iOS: "17.0" # shared by targets without an override
        targets:
          TextView:
            platform: iOS
            deploymentTarget: 17.0
            dependencies:
              - target: TextViewShareExtension
                embed: true
              - target: TextViewWidgets
                embed: true
          TextViewShareExtension:
            deploymentTarget: '17.0'
          TextViewWidgets: {}
        schemes:
          TextView: {}
        """).lstrip("\n")
    catalogs = (
        "App/Localizable.xcstrings",
        "App/InfoPlist.xcstrings",
        "App/AppShortcuts.xcstrings",
        "Extensions/ShareExtension/Localizable.xcstrings",
        "Extensions/Widgets/Localizable.xcstrings",
    )

    def setUp(self):
        super().setUp()
        self.write("project.yml", self.project)
        for catalog in self.catalogs:
            self.write(catalog, json.dumps({"sourceLanguage": "ko", "strings": {}}))

    def test_valid_project_accepts_separate_mappings_and_all_catalogs(self):
        self.assertEqual(check_project_contract(self.root), [])
        status, output = self.run_cli()
        self.assertEqual(status, 0, output)

    def test_default_cli_rejects_korean_name_in_text(self):
        self.write("App/Example.swift", "Text(item.koreanName)\n")
        status, output = self.run_cli()
        self.assertEqual(status, 1, output)
        self.assertIn("App/Example.swift:1: E_KOREAN_NAME_UI", output)
        self.assertIn("Korean name UI: 1 issue(s).", output)

    def test_duplicate_yaml_keys_include_list_items_and_flow_mappings(self):
        project = self.project.replace("embed: true", "embed: true\n        'embed': false", 1)
        self.write("project.yml", project + """
settings:
  base: { FLAG: true, "FLAG": false }
  shell: |
    value: one
    value: two
""")
        issues = check_project_contract(self.root)
        self.assertEqual(len(issues), 2, issues)
        self.assertIn("E_PROJECT_DUPLICATE_KEY duplicate key 'embed'", issues[0])
        self.assertIn("E_PROJECT_DUPLICATE_KEY duplicate key 'FLAG'", issues[1])

    def test_deployment_targets_extensions_embedding_and_scheme(self):
        project = (
            self.project.replace("deploymentTarget: 17.0", "deploymentTarget: 18.0")
            .replace("deploymentTarget: '17.0'", "deploymentTarget: '16.0'")
            .replace("embed: true", "embed: false", 1)
            .replace("- target: TextViewWidgets", "- package: TextViewWidgets")
            .replace("  TextViewWidgets: {}", "  OtherWidgets: {}")
            .replace("schemes:\n  TextView: {}", "schemes:\n  TextViewDebug: {}")
        )
        self.write("project.yml", project)
        self.assertEqual(check_project_contract(self.root), [
            "project.yml: E_PROJECT_DEPLOYMENT_TARGET TextView must deploy to iOS 17.0",
            "project.yml: E_PROJECT_DEPLOYMENT_TARGET TextViewShareExtension must deploy to iOS 17.0",
            "project.yml: E_PROJECT_TARGET missing TextViewWidgets target",
            "project.yml: E_PROJECT_EXTENSION_EMBED TextView must embed TextViewShareExtension",
            "project.yml: E_PROJECT_EXTENSION_EMBED TextView must embed TextViewWidgets",
            "project.yml: E_PROJECT_SCHEME missing TextView scheme",
        ])

    def test_each_catalog_is_required_with_korean_source_language(self):
        for catalog in self.catalogs:
            with self.subTest(catalog=catalog):
                (self.root / catalog).unlink()
                self.assertEqual(check_project_contract(self.root), [
                    f"{catalog}: E_XCSTRINGS_MISSING required string catalog",
                ])
                self.write(catalog, '{"sourceLanguage": "en"}')
                self.assertEqual(check_project_contract(self.root), [
                    f"{catalog}: E_XCSTRINGS_SOURCE_LANGUAGE sourceLanguage must be ko",
                ])
                self.write(catalog, '{"sourceLanguage": "ko"}')

    def test_invalid_catalog_json_has_a_distinct_diagnostic(self):
        self.write(self.catalogs[0], '{"sourceLanguage":')
        self.assertEqual(
            [issue.split(": ", 2)[:2] for issue in check_project_contract(self.root)],
            [[self.catalogs[0], "E_XCSTRINGS_JSON Expecting value"]],
        )

    def test_cli_checks_the_contract_only_without_positional_paths(self):
        (self.root / "project.yml").unlink()
        self.write("App/Example.swift", "let value = 42")
        status, output = self.run_cli()
        self.assertEqual(status, 1, output)
        self.assertIn("project.yml: E_PROJECT_YAML", output)
        status, output = self.run_cli("App/Example.swift")
        self.assertEqual(status, 0, output)


if __name__ == "__main__":
    unittest.main()
