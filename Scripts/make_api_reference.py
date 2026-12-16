#!/usr/bin/env python3
"""Generate docs/API.md: every public symbol of the Gosling library with
its doc comment, parsed straight from the Swift sources so it never
drifts.

Run it from the package root:

    python3 Scripts/make_api_reference.py           # write docs/API.md
    python3 Scripts/make_api_reference.py --check   # exit 1 if stale

Standard library only. The parser is line-based and brace-tracking:
strings and `//` comments are masked before braces are counted, and a
stack of enclosing type declarations says where each member lives.
"""

import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SOURCE_DIR = os.path.join(ROOT, "Sources", "Gosling")
OUTPUT_PATH = os.path.join(ROOT, "docs", "API.md")

STALE_MESSAGE = "docs/API.md is stale: run Scripts/make_api_reference.py"

# Directories under Sources/Gosling the walk skips.
SKIP_DIRS = {"Fixtures", "Gosling.docc"}

# CoreBluetooth delegate callbacks are plumbing, not API: one line notes them.
DELEGATE_FUNCS = {"centralManager", "centralManagerDidUpdateState", "peripheral"}

PUBLIC_RE = re.compile(r"\b(public|open)\b")
TYPE_DECL_RE = re.compile(
    r"\b(?:public|open)\b[^{};]*?\b(struct|enum|class|actor|protocol)\s+(\w+)"
)
EXTENSION_RE = re.compile(r"\b(public\s+)?extension\s+(\w+)")
FUNC_RE = re.compile(r"\bfunc\s+(\w+)")
INIT_RE = re.compile(r"\binit(\?)?")
VARLET_RE = re.compile(r"\b(var|let)\s+(\w+)")
SUBSCRIPT_RE = re.compile(r"\bsubscript\b")
TYPEALIAS_RE = re.compile(r"\btypealias\s+(\w+)")
CASE_RE = re.compile(r"\bcase\s+(\w+)")
BARE_CASE_RE = re.compile(r"^\s*case\s+\w")
ATTR_ONLY_RE = re.compile(r"^\s*@[A-Za-z_][\w.]*(\([^)]*\))?\s*$")

# DocC symbol link ``Foo/bar`` becomes inline code `Foo.bar`.
DOCLINK_RE = re.compile(r"``([A-Za-z_]\w*)/([^`\s]+)``")


# --------------------------------------------------------------------------
# Scanning one line: strings and comments masked so they cannot fool the
# brace counter or the declaration regexes.


def _scan(line, in_string):
    """Scan one line.

    Returns (code, masked, in_string, ops): `code` keeps string contents
    but drops `//` comments; `masked` blanks string contents and comments
    (same length, positions align); `ops` lists (index-in-code, brace)
    outside strings and comments, in order.
    """
    code = []
    masked = []
    ops = []
    i = 0
    n = len(line)
    while i < n:
        ch = line[i]
        if in_string:
            if ch == "\\" and i + 1 < n:
                code.append(ch)
                code.append(line[i + 1])
                masked.append("  ")
                i += 2
                continue
            code.append(ch)
            masked.append(" ")
            if ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            code.append(ch)
            masked.append(" ")
            i += 1
            continue
        if ch == "/" and i + 1 < n and line[i + 1] == "/":
            break  # comment: the rest of the line is not code
        if ch in "{}":
            ops.append((len(code), ch))
        code.append(ch)
        masked.append(ch)
        i += 1
    return "".join(code), "".join(masked), in_string, ops


def _find_brace_end(masked):
    """Index of the first `{` outside parentheses, or None. Paren balance
    is the count of `(` minus `)` seen so far."""
    depth = 0
    for i, ch in enumerate(masked):
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        elif ch == "{" and depth <= 0:
            return i
    return None


def _paren_balance(masked):
    return masked.count("(") - masked.count(")")


# --------------------------------------------------------------------------
# Signatures


def _extract_signature(lines, idx, code, masked, is_property):
    """The declaration text from the first keyword up to (not including)
    the opening `{` or the end of the line, joined across lines while
    parentheses are unbalanced, whitespace collapsed. For var/let, drop
    any `= value` default. Returns (signature, last line consumed)."""
    start = PUBLIC_RE.search(masked)
    start_at = start.start() if start else 0
    c = code[start_at:]
    m = masked[start_at:]
    next_idx = idx

    end = _find_brace_end(m)
    while end is None and _paren_balance(m) > 0 and next_idx + 1 < len(lines):
        next_idx += 1
        code2, masked2, _, _ = _scan(lines[next_idx], False)
        c += "\n" + code2
        m += "\n" + masked2
        end = _find_brace_end(m)

    if end is not None:
        c = c[:end]
        m = m[:end]

    if is_property:
        # Cut the `= value` default on the joined text while the
        # code/masked strings still share indices.
        c, m = _cut_default(c, m)

    sig = " ".join(c.split())
    # Lines joined with a space leave "func foo( bar" and "bar )" gaps;
    # tighten around the parentheses the signature spans.
    sig = re.sub(r"\(\s+", "(", sig)
    sig = re.sub(r"\s+\)", ")", sig)
    return sig, next_idx


def _cut_default(code, masked):
    """Drop a top-level ` = value` tail from a var/let signature."""
    depth = 0
    for i, ch in enumerate(masked):
        if ch in "([":
            depth += 1
        elif ch in ")]":
            depth -= 1
        prev = masked[i - 1] if i > 0 else ""
        if (
            ch == "="
            and depth == 0
            and masked[i + 1 : i + 2] != "="
            and prev not in "=!<>+-*/%&|^"
        ):
            return code[:i].rstrip(), masked[:i].rstrip()
    return code, masked


# --------------------------------------------------------------------------
# Names and headings


def _split_top_level(params):
    """Split a parameter list on top-level commas."""
    parts = []
    depth = 0
    current = []
    for ch in params:
        if ch in "([":
            depth += 1
        elif ch in ")]":
            depth -= 1
        if ch == "," and depth == 0:
            parts.append("".join(current))
            current = []
        else:
            current.append(ch)
    if current:
        parts.append("".join(current))
    return [p.strip() for p in parts if p.strip()]


def _param_labels(params):
    """Argument labels of a parameter list (`_` for unlabeled)."""
    labels = []
    for param in _split_top_level(params):
        if ":" in param:
            head = param.split(":", 1)[0].strip().split()
            labels.append(head[0] if head else "_")
        else:
            labels.append("_")
    return labels


def _parens_at(text, start):
    """The balanced parenthesized run starting at text[start] == '(',
    including the parentheses. None when unbalanced/absent."""
    if start >= len(text) or text[start] != "(":
        return None
    depth = 0
    for i in range(start, len(text)):
        if text[i] == "(":
            depth += 1
        elif text[i] == ")":
            depth -= 1
            if depth == 0:
                return text[start : i + 1]
    return None


def member_heading(signature):
    """Display heading: keyword + name + argument labels for callables,
    bare name for properties, typealiases and cases without payloads."""
    m = re.search(r"\bfunc\s+(\w+)\s*\(", signature)
    if m:
        params = _parens_at(signature, m.end() - 1)
        labels = ", ".join(_param_labels(params[1:-1])) if params else ""
        return "func {}({})".format(m.group(1), labels)

    m = re.search(r"\binit(\?)?\s*\(", signature)
    if m:
        params = _parens_at(signature, m.end() - 1)
        labels = ", ".join(_param_labels(params[1:-1])) if params else ""
        return "init{}({})".format(m.group(1) or "", labels)

    m = re.search(r"\bsubscript\s*\(", signature)
    if m:
        params = _parens_at(signature, m.end() - 1)
        labels = ", ".join(_param_labels(params[1:-1])) if params else ""
        return "subscript({})".format(labels)

    m = re.match(r"case\s+(\w+)", signature)
    if m:
        rest = signature[m.end() :].lstrip()
        if rest.startswith("("):
            params = _parens_at(rest, 0)
            if params:
                return "case {}{}".format(m.group(1), params)
        return "case {}".format(m.group(1))

    m = re.search(r"\b(?:var|let)\s+(\w+)", signature)
    if m:
        return m.group(1)

    m = re.search(r"\btypealias\s+(\w+)", signature)
    if m:
        return "typealias {}".format(m.group(1))

    return signature


def _convert_doc(lines):
    """Join doc lines, Markdown kept, DocC symbol links to inline code."""
    text = "\n".join(lines)
    text = DOCLINK_RE.sub(r"`\1.\2`", text)
    return _bold_headings(text)


def _bold_headings(text):
    """Markdown headings inside a doc comment (`# What these are`) would
    become top-level page headings. Turn every `#... ` line outside a
    ``` fence into a bold line; fenced code keeps its text."""
    out = []
    in_fence = False
    for line in text.split("\n"):
        if line.lstrip().startswith("```"):
            in_fence = not in_fence
            out.append(line)
            continue
        if not in_fence:
            m = re.match(r"^#+ ", line)
            if m:
                line = "**{}**".format(line[m.end():].rstrip())
        out.append(line)
    return "\n".join(out)


# --------------------------------------------------------------------------
# Parsing one file


class _Frame:
    """One enclosing type declaration on the stack."""

    __slots__ = ("kind", "name", "body_depth", "is_public")

    def __init__(self, kind, name, body_depth, is_public):
        self.kind = kind
        self.name = name
        self.body_depth = body_depth
        self.is_public = is_public


class _Symbol:
    """One parsed public declaration."""

    __slots__ = ("category", "path", "name", "owner", "signature", "doc", "order")

    def __init__(self, category, path, name, owner, signature, doc, order):
        self.category = category  # 'type' | 'member'
        self.path = path          # repo-relative file
        self.name = name          # declaration name (types) / heading input
        self.owner = owner        # dotted owner path ("" at top level)
        self.signature = signature
        self.doc = doc
        self.order = order        # (file index, line index) for ordering


def _member_keyword(masked):
    """(keyword, name) for a member declaration line, or None."""
    m = FUNC_RE.search(masked)
    if m:
        return "func", m.group(1)
    m = INIT_RE.search(masked)
    if m:
        return "init", "init" + (m.group(1) or "")
    m = VARLET_RE.search(masked)
    if m:
        return m.group(1), m.group(2)
    if SUBSCRIPT_RE.search(masked):
        return "subscript", "subscript"
    m = TYPEALIAS_RE.search(masked)
    if m:
        return "typealias", m.group(1)
    return None


def parse_file(path, relpath, file_index):
    """Parse one Swift file. Returns (symbols, saw_delegate_callbacks)."""
    symbols = []
    saw_delegates = False
    stack = []
    doc = []
    depth = 0
    in_string = False
    multiline = False

    with open(path, encoding="utf-8") as handle:
        lines = handle.read().splitlines()

    def owner_path():
        # Extension frames carry the extended type's name, so their
        # members attach to it just like the declaration's own.
        return ".".join(f.name for f in stack)

    def public_extension():
        return any(f.kind == "extension" and f.is_public for f in stack)

    idx = 0
    while idx < len(lines):
        raw = lines[idx]
        stripped = raw.strip()
        order = (file_index, idx)

        # Multi-line string literals: skipped wholesale.
        if multiline:
            if '"""' in raw:
                multiline = False
            idx += 1
            continue
        if stripped.startswith('"""') and raw.count('"""') < 2:
            multiline = True
            idx += 1
            continue

        # Doc comment lines: the pending doc block.
        if stripped.startswith("///"):
            doc.append(stripped[4:] if stripped.startswith("/// ") else "")
            idx += 1
            continue

        if stripped == "":
            doc = []
            idx += 1
            continue

        start_depth = depth
        code, masked, _, ops = _scan(raw, in_string)
        in_string = False  # single-line strings never span lines

        # An attribute-only line sits between the doc block and the
        # declaration: it keeps the pending doc, is not a declaration.
        if ATTR_ONLY_RE.match(code):
            for _, ch in ops:
                depth += 1 if ch == "{" else -1
            idx += 1
            continue

        pending_type = None  # (kind, name, is_public) awaiting its '{'
        category = None
        name = ""
        keyword = None
        is_property = False
        multi_case = False

        type_match = TYPE_DECL_RE.search(masked)
        ext_match = EXTENSION_RE.search(masked)
        if type_match:
            pending_type = (type_match.group(1), type_match.group(2), True)
            category = "type"
            name = type_match.group(2)
        elif ext_match:
            pending_type = ("extension", ext_match.group(2), bool(ext_match.group(1)))
        elif PUBLIC_RE.search(masked):
            found = _member_keyword(masked)
            if found:
                keyword, name = found
                if keyword == "func" and name in DELEGATE_FUNCS:
                    saw_delegates = True  # plumbing, not API
                    keyword = None
                else:
                    category = "member"
                    is_property = keyword in ("var", "let")
        elif BARE_CASE_RE.match(masked):
            # Enum cases carry no modifier: public when the enum they sit
            # directly inside is public. `case a, b` yields one entry each.
            top = stack[-1] if stack else None
            if top and top.kind == "enum" and top.is_public and start_depth == top.body_depth:
                m = CASE_RE.search(masked)
                keyword_end = re.match(r"\s*case\b", masked).end()
                parts = [p.strip() for p in _split_top_level(masked[keyword_end:])]
                parts = [p for p in parts if p]
                if len(parts) > 1:
                    for part in parts:
                        case_name = re.match(r"\w+", part)
                        if case_name:
                            symbols.append(
                                _Symbol(
                                    "member",
                                    relpath,
                                    case_name.group(0),
                                    owner_path(),
                                    "case {}".format(part),
                                    _convert_doc(doc),
                                    order,
                                )
                            )
                    multi_case = True
                else:
                    keyword = "case"
                    name = m.group(1)
                    category = "member"
        elif public_extension():
            found = _member_keyword(masked)
            if found:
                keyword, name = found
                category = "member"
                is_property = keyword in ("var", "let")

        decl_line = idx
        if category and not multi_case:
            signature, idx = _extract_signature(lines, idx, code, masked, is_property)
            symbols.append(
                _Symbol(
                    category,
                    relpath,
                    name,
                    # Types keep their enclosing path too, so a nested type
                    # gets its full dotted path (HistorySync.Event).
                    owner_path(),
                    signature,
                    _convert_doc(doc),
                    order,
                )
            )
        doc = []

        # Brace bookkeeping: push the declared type at its '{', pop when
        # the depth falls back below a frame's body. A multi-line
        # signature may have consumed further lines (the body's '{' often
        # lives on the last one), so every line up to idx counts.
        pushed = False
        for line_no in range(decl_line, idx + 1):
            _, _, _, line_ops = _scan(lines[line_no], False)
            for _, ch in line_ops:
                if ch == "{":
                    depth += 1
                    if pending_type and not pushed:
                        stack.append(
                            _Frame(pending_type[0], pending_type[1], depth, pending_type[2])
                        )
                        pushed = True
                else:
                    depth -= 1
                    while stack and stack[-1].body_depth > depth:
                        stack.pop()
        idx += 1

    return symbols, saw_delegates


# --------------------------------------------------------------------------
# Document model and rendering


def source_files():
    """Every .swift under Sources/Gosling, sorted by path, skipping
    Fixtures/ and Gosling.docc/."""
    found = []
    for dirpath, dirnames, filenames in os.walk(SOURCE_DIR):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        for filename in sorted(filenames):
            if filename.endswith(".swift"):
                full = os.path.join(dirpath, filename)
                found.append((full, os.path.relpath(full, ROOT)))
    return sorted(found, key=lambda pair: pair[1])


def collect(symbols):
    """Merge parsed symbols into {dotted path: type info} plus the free
    top-level symbols, if any."""
    types = {}
    free = []
    for symbol in symbols:
        if symbol.category == "type":
            path = symbol.owner + ("." + symbol.name if symbol.owner else symbol.name)
            info = types.setdefault(
                path,
                {
                    "path": path,
                    "signature": None,
                    "doc": "",
                    "decl_path": None,
                    "order": symbol.order,
                    "members": [],
                },
            )
            if info["signature"] is None:
                info.update(
                    signature=symbol.signature,
                    doc=symbol.doc,
                    decl_path=symbol.path,
                    order=symbol.order,
                )
        elif symbol.owner:
            types.setdefault(
                symbol.owner,
                {
                    "path": symbol.owner,
                    "signature": None,
                    "doc": "",
                    "decl_path": None,
                    "order": symbol.order,
                    "members": [],
                },
            )["members"].append(symbol)
        else:
            free.append(symbol)
    return types, free


def _anchor(name):
    """GitHub anchor: lower-case, spaces to '-', punctuation dropped
    except '-'."""
    anchor = re.sub(r"[^a-z0-9\- ]", "", name.lower())
    return anchor.replace(" ", "-")


def _member_group(symbol):
    """Ordering inside a type: initializers, then properties, then
    methods."""
    if re.search(r"\binit\b", symbol.signature):
        return 0
    if re.search(r"\b(func|subscript)\b", symbol.signature):
        return 2
    return 1


PREAMBLE = [
    "# Gosling API reference",
    "",
    "Generated by `Scripts/make_api_reference.py` from the doc comments in "
    "`Sources/Gosling`. Do not edit",
    "by hand; run the script after changing a public symbol. The wire protocol "
    "behind these types is in",
    "[PROTOCOL.md](PROTOCOL.md).",
    "",
]


def render(types, free, saw_delegates):
    """The full docs/API.md text."""
    out = list(PREAMBLE)

    # Every type with a signature is a section, top-level or nested,
    # alphabetical by its full dotted path.
    section_names = sorted(
        (name for name in types if types[name]["signature"]),
        key=lambda n: (n.lower(), n),
    )
    if section_names:
        out.append("## Contents")
        for name in section_names:
            out.append("- [{}](#{})".format(name, _anchor(name)))
        out.append("")

    for name in section_names:
        _render_type(out, types[name], types)

    if free:
        out.append("## Other symbols")
        out.append("")
        for symbol in sorted(free, key=lambda s: s.order):
            _render_member(out, symbol)

    if saw_delegates:
        out.append("CoreBluetooth delegate callbacks (internal plumbing)")
        out.append("")

    return "\n".join(out).rstrip("\n") + "\n"


def _render_type(out, info, types):
    out.append("## {}".format(info["path"]))
    out.append("")
    if info["signature"]:
        out.append("`{}`".format(info["signature"]))
        out.append("")
    if info["doc"]:
        out.append(info["doc"])
        out.append("")

    # Nested types get their own top-level sections; link them here so
    # the parent points at where its children are documented.
    prefix = info["path"] + "."
    children = sorted(
        (
            t
            for name, t in types.items()
            if name.startswith(prefix)
            and "." not in name[len(prefix) :]
            and t["signature"]
        ),
        key=lambda t: (t["path"].lower(), t["path"]),
    )
    if children:
        links = ", ".join(
            "[{}](#{})".format(child["path"], _anchor(child["path"]))
            for child in children
        )
        out.append("Nested types: {}".format(links))
        out.append("")

    members = sorted(info["members"], key=lambda s: (_member_group(s), s.order))
    if members:
        out.append("### Members")
        out.append("")
    for symbol in members:
        _render_member(out, symbol)

    if info["decl_path"]:
        others = {s.path for s in info["members"]} - {info["decl_path"]}
        if others:
            out.append(
                "Defined in `{}` (and the files of its extensions).".format(
                    info["decl_path"]
                )
            )
        else:
            out.append("Defined in `{}`.".format(info["decl_path"]))
        out.append("")


def _render_member(out, symbol):
    out.append("#### `{}`".format(member_heading(symbol.signature)))
    out.append("")
    out.append("```swift")
    out.append(symbol.signature)
    out.append("```")
    out.append("")
    if symbol.doc:
        out.append(symbol.doc)
        out.append("")


def generate():
    """Parse the tree and render. Returns (text, symbol count)."""
    symbols = []
    saw_delegates = False
    for file_index, (full, rel) in enumerate(source_files()):
        file_symbols, delegates = parse_file(full, rel, file_index)
        symbols.extend(file_symbols)
        saw_delegates = saw_delegates or delegates
    types, free = collect(symbols)
    text = render(types, free, saw_delegates)
    count = len(free) + sum(
        len(t["members"]) + (1 if t["signature"] else 0) for t in types.values()
    )
    return text, count


def main(argv):
    check = "--check" in argv[1:]
    text, count = generate()
    if check:
        current = None
        if os.path.exists(OUTPUT_PATH):
            with open(OUTPUT_PATH, encoding="utf-8") as handle:
                current = handle.read()
        if current != text:
            print(STALE_MESSAGE, file=sys.stderr)
            return 1
        return 0
    os.makedirs(os.path.dirname(OUTPUT_PATH), exist_ok=True)
    with open(OUTPUT_PATH, "w", encoding="utf-8") as handle:
        handle.write(text)
    print("wrote {}: {} public symbols".format(os.path.relpath(OUTPUT_PATH, ROOT), count))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
