#!/usr/bin/env python3
"""Tests for Scripts/make_api_reference.py.

Run from the package root:

    python3 -m unittest Scripts/test_make_api_reference.py

The parse cases build small Swift snippets and check what the generator
picks up; the --check case copies the script into a temp tree of its own
(the script resolves its root from __file__) and runs it as a subprocess.
"""

import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import make_api_reference as m


def parse_snippet(source):
    """Parse one Swift snippet; return the list of rendered symbols'
    (heading, signature, doc) triples plus the full render text."""
    path = os.path.join(tempfile.mkdtemp(), "Snippet.swift")
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(textwrap.dedent(source))
    symbols, delegates = m.parse_file(path, "Sources/Gosling/Snippet.swift", 0)
    types, free = m.collect(symbols)
    text = m.render(types, free, delegates)
    return symbols, types, free, text


class DeclarationTests(unittest.TestCase):
    def test_public_let_listed_internal_var_not(self):
        _, types, _, text = parse_snippet(
            """
            /// The thing apps read.
            public struct Widget {
                /// Documented public value.
                public let name: String

                var secret: Int
            }
            """
        )
        widget = types["Widget"]
        names = [s.name for s in widget["members"]]
        self.assertIn("name", names)
        self.assertNotIn("secret", names)
        self.assertIn("Documented public value.", text)
        # `name` is public without `internal(set)` noise in its signature.
        sig = [s for s in widget["members"] if s.name == "name"][0].signature
        self.assertEqual(sig, "public let name: String")

    def test_public_enum_cases_with_docs(self):
        symbols, types, _, text = parse_snippet(
            """
            /// A choice.
            public enum Choice {
                /// The first option.
                case first

                /// The second option, with a value.
                case second(Int)

                case hidden
            }
            """
        )
        choice = types["Choice"]
        headings = [m.member_heading(s.signature) for s in choice["members"]]
        # Cases carry no modifier; all are listed, documented or not.
        self.assertEqual(headings, ["case first", "case second(Int)", "case hidden"])
        self.assertIn("The first option.", text)
        self.assertIn("The second option, with a value.", text)

    def test_internal_enum_cases_not_listed(self):
        _, types, _, _ = parse_snippet(
            """
            enum Choice {
                case first
            }
            """
        )
        self.assertNotIn("Choice", types)

    def test_attribute_between_doc_and_declaration_keeps_doc(self):
        _, types, _, text = parse_snippet(
            """
            public struct Tool {
                /// Says it cannot fail the way you expect.
                @discardableResult
                public static func poke() -> Int { 1 }
            }
            """
        )
        members = types["Tool"]["members"]
        self.assertEqual(len(members), 1)
        self.assertEqual(members[0].doc, "Says it cannot fail the way you expect.")
        self.assertIn("Says it cannot fail", text)

    def test_multiline_signature_joined(self):
        _, types, _, text = parse_snippet(
            """
            public struct Analyzer {
                /// Measures the thing.
                public func measure(
                    from start: Date,
                    to end: Date,
                    smoothing: Double = 0.5
                ) -> Double { 0 }
            }
            """
        )
        member = types["Analyzer"]["members"][0]
        self.assertEqual(
            member.signature,
            "public func measure(from start: Date, to end: Date, "
            "smoothing: Double = 0.5) -> Double",
        )
        self.assertEqual(
            m.member_heading(member.signature), "func measure(from, to, smoothing)"
        )
        # The rendered fence holds the joined one-liner.
        self.assertIn(
            "public func measure(from start: Date, to end: Date, "
            "smoothing: Double = 0.5) -> Double",
            text,
        )

    def test_extension_members_merge_into_type(self):
        dirpath = tempfile.mkdtemp()
        swift = os.path.join(dirpath, "Widget.swift")
        ext = os.path.join(dirpath, "Widget+Extra.swift")
        with open(swift, "w", encoding="utf-8") as handle:
            handle.write(
                textwrap.dedent(
                    """
                    /// The widget.
                    public struct Widget {
                        /// Its size.
                        public let size: Int
                    }
                    """
                )
            )
        with open(ext, "w", encoding="utf-8") as handle:
            handle.write(
                textwrap.dedent(
                    """
                    extension Widget {
                        /// Polishes it.
                        public func polish() {}
                    }
                    """
                )
            )
        symbols = []
        symbols += m.parse_file(swift, "Sources/Gosling/Widget.swift", 0)[0]
        symbols += m.parse_file(ext, "Sources/Gosling/Widget+Extra.swift", 1)[0]
        types, free = m.collect(symbols)
        self.assertEqual(free, [])
        widget = types["Widget"]
        members = {s.name for s in widget["members"]}
        self.assertEqual(members, {"size", "polish"})
        # The declaration file is Widget.swift; the member came from the
        # extension file, so the "and the files of its extensions" note
        # must appear in the render.
        text = m.render(types, free, False)
        self.assertIn(
            "Defined in `Sources/Gosling/Widget.swift` "
            "(and the files of its extensions).",
            text,
        )
        # The extension file sorts first (+ before .), so the members are
        # collected before the declaration: the signature must still land.
        self.assertEqual(widget["signature"], "public struct Widget")

    def test_braces_in_strings_and_comments_do_not_break_depth(self):
        _, types, _, _ = parse_snippet(
            """
            public struct Parser {
                // A comment with a { brace and a } brace
                public let template = "{not a type {"  // } trailing

                /// Parses.
                public func parse(_ input: String) -> String { input }
            }
            """
        )
        parser = types["Parser"]
        names = [s.name for s in parser["members"]]
        self.assertEqual(names, ["template", "parse"])
        template = [s for s in parser["members"] if s.name == "template"][0]
        # The `= value` default is dropped from var/let signatures.
        self.assertEqual(template.signature, "public let template")

    def test_docc_links_converted(self):
        _, types, _, text = parse_snippet(
            """
            public struct Reader {
                /// Reads via ``Reader/read`` and ``Widget/polish``.
                public func read() {}
            }
            """
        )
        self.assertIn("`Reader.read`", text)
        self.assertIn("`Widget.polish`", text)
        self.assertNotIn("``Reader/read``", text)

    def test_delegate_callbacks_skipped_with_note(self):
        path = os.path.join(tempfile.mkdtemp(), "Delegate.swift")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(
                textwrap.dedent(
                    """
                    public class Scanner {
                        public func centralManager(
                            _ central: Central,
                            didDiscover peripheral: Peripheral,
                            advertisementData: [AnyHashable: Any],
                            rssi: Int
                        ) {}

                        /// Starts scanning.
                        public func start() {}
                    }
                    """
                )
            )
        symbols, delegates = m.parse_file(
            path, "Sources/Gosling/Delegate.swift", 0
        )
        self.assertTrue(delegates)
        names = [s.name for s in symbols if s.category == "member"]
        self.assertEqual(names, ["start"])
        types, free = m.collect(symbols)
        text = m.render(types, free, delegates)
        self.assertIn("CoreBluetooth delegate callbacks (internal plumbing)", text)

    def test_private_nested_helper_not_public(self):
        _, types, _, _ = parse_snippet(
            """
            public struct Outer {
                /// Does the work.
                public func work() -> Int { inner() }

                private func inner() -> Int { 0 }
            }
            """
        )
        names = [s.name for s in types["Outer"]["members"]]
        self.assertEqual(names, ["work"])

    def test_nested_type_full_path_with_members(self):
        _, types, _, text = parse_snippet(
            """
            /// The sync session.
            public class Sync {
                /// What the session reports.
                public enum Event {
                    /// A burst began.
                    case burstStart

                    /// A record arrived.
                    case record(DataPacket)

                    /// Two at once.
                    case a, b
                }

                /// Starts the sync.
                public func start() {}
            }
            """
        )
        # The nested enum is keyed by its full dotted path, not "Event".
        event = types["Sync.Event"]
        self.assertEqual(event["signature"], "public enum Event")
        headings = [m.member_heading(s.signature) for s in event["members"]]
        self.assertEqual(
            headings,
            ["case burstStart", "case record(DataPacket)", "case a", "case b"],
        )
        # Its members render under a top-level section titled by the
        # full path, with docs, and the parent links to it.
        self.assertIn("## Sync.Event", text)
        self.assertIn("#### `case burstStart`", text)
        self.assertIn("A burst began.", text)
        self.assertIn("case b", text)
        self.assertIn("Nested types: [Sync.Event](#syncevent)", text)
        self.assertIn("- [Sync.Event](#syncevent)", text)
        # The parent keeps its own members, not the nested type's.
        parent_names = [s.name for s in types["Sync"]["members"]]
        self.assertEqual(parent_names, ["start"])

    def test_doc_headings_become_bold_outside_code_fences(self):
        _, types, _, text = parse_snippet(
            """
            /// # What these are
            ///
            /// ```swift
            /// # not a heading
            /// ```
            public struct Packet {
                /// Wire layout: the payload.
                public let payload: Data
            }
            """
        )
        # The heading outside the fence is bolded, never a page heading.
        self.assertIn("**What these are**", text)
        self.assertNotIn("\n# What these are", text)
        # Inside the fence the line is untouched.
        self.assertIn("# not a heading", text)
        self.assertEqual(types["Packet"]["members"][0].doc, "Wire layout: the payload.")


class CheckModeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        scripts = os.path.join(self.tmp, "Scripts")
        os.makedirs(scripts)
        self.script = os.path.join(scripts, "make_api_reference.py")
        shutil.copy(
            os.path.join(os.path.dirname(os.path.abspath(__file__)),
                         "make_api_reference.py"),
            self.script,
        )
        source = os.path.join(self.tmp, "Sources", "Gosling")
        os.makedirs(source)
        with open(os.path.join(source, "Thing.swift"), "w", encoding="utf-8") as f:
            f.write(
                "/// A thing.\npublic struct Thing {\n"
                "    /// Its value.\n    public let value: Int\n}\n"
            )
        self.docs = os.path.join(self.tmp, "docs")

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def run_script(self):
        return subprocess.run(
            [sys.executable, self.script],
            capture_output=True,
            text=True,
        )

    def test_check_fails_when_stale(self):
        # No docs/API.md at all: stale.
        result = subprocess.run(
            [sys.executable, self.script, "--check"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn(m.STALE_MESSAGE, result.stderr)

        # Write it, then perturb it: still stale.
        self.assertEqual(self.run_script().returncode, 0)
        with open(os.path.join(self.docs, "API.md"), "a", encoding="utf-8") as f:
            f.write("<!-- hand edit -->\n")
        result = subprocess.run(
            [sys.executable, self.script, "--check"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn(m.STALE_MESSAGE, result.stderr)

    def test_check_passes_when_fresh(self):
        self.assertEqual(self.run_script().returncode, 0)
        self.assertTrue(os.path.exists(os.path.join(self.docs, "API.md")))
        result = subprocess.run(
            [sys.executable, self.script, "--check"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()