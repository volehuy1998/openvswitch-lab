#!/usr/bin/env bash
#
# check-source-citations.sh
#
# Enforces the curriculum's source-citation convention: a citation names the
# code object it refers to, then the file that holds it, and never a line
# number. A name can be found with grep in any checkout; a line number is true
# only at one tag and tells the reader nothing about what lives there.
#
#   Good:  `tun_key_to_attr()` in `lib/odp-util.c`
#          `struct frozen_metadata` in `ofproto/ofproto-dpif-rid.h`
#          the `trunks` column of the `Port` table in `vswitchd/vswitch.xml`
#   Bad:   `lib/odp-util.c:3159-3220`
#          `odp-util.c` (no directory, so the reader cannot find it)
#          "the assignment at line 3738"
#
# Usage:
#   scripts/check-source-citations.sh                  Scan files staged for commit.
#   scripts/check-source-citations.sh --files PATH...  Scan the given files.
#   scripts/check-source-citations.sh --all            Scan every labs/*/LAB.md.
#   scripts/check-source-citations.sh --resolve P:N    Name the object at P line N.
#
# The --resolve mode is an authoring aid, not part of the check. Give it a path
# and a line number in the OVS tree and it prints the enclosing function,
# structure, macro, schema column, or test, which is the name the citation
# should carry. Confirm the answer by reading the file before writing it into a
# lab; the resolver is a first guess, not an oracle.
#
# The OVS tree is read from $OVS_SRC, defaulting to /home/engineer/ovs. When
# that tree is absent the checks that need it are skipped and the rest still
# run, so the script works on a machine without the source checked out.
#
# Exit status is non-zero if any error is found. Warnings do not fail the run.

set -u

ovs_src="${OVS_SRC:-/home/engineer/ovs}"

if ! command -v python3 >/dev/null 2>&1; then
    echo "check-source-citations.sh needs python3, which was not found."
    exit 1
fi

collect_staged_files () {
    # Added, copied, modified, renamed files staged in the index.
    git diff --cached --name-only --diff-filter=ACMR
}

collect_all_labs () {
    git ls-files 'labs/*/LAB.md'
}

mode="check"
files=""

if test "$#" -gt 0; then
    case "$1" in
        --files)
            shift
            files="$*"
            ;;
        --all)
            files="$(collect_all_labs)"
            ;;
        --resolve)
            shift
            mode="resolve"
            files="${1:-}"
            if test -z "$files"; then
                echo "Usage: scripts/check-source-citations.sh --resolve PATH:LINE"
                exit 1
            fi
            ;;
        *)
            echo "Unknown option: $1"
            echo "Usage: scripts/check-source-citations.sh [--files PATH... | --all | --resolve PATH:LINE]"
            exit 1
            ;;
    esac
else
    files="$(collect_staged_files)"
fi

repo_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"

python3 - "$mode" "$ovs_src" "$repo_root" $files <<'PYTHON_PROGRAM'
import os
import re
import sys

mode = sys.argv[1]
ovs_src = sys.argv[2]
repo_root = sys.argv[3]
targets = sys.argv[4:]

have_tree = os.path.isdir(ovs_src)

# Extensions that name a file in the OVS source tree. Anything else in
# backticks is prose, a command, or a repository-internal path.
SOURCE_EXT = r'(?:c|h|py|at|xml|rst|man|in|sh|ac|am|m4)'

# A citation that still carries a line number, with or without the opening
# backtick, with or without a range. This is the form being retired.
LINE_CITE = re.compile(
    r'(?<![A-Za-z0-9_/.+-])(?P<path>[A-Za-z0-9_/.+-]+\.' + SOURCE_EXT + r'):(?P<line>\d+(?:-\d+)?)'
)

# A well-formed path citation: a backticked path with no line number.
PATH_CITE = re.compile(r'`(?P<path>[A-Za-z0-9_/.+-]+\.' + SOURCE_EXT + r')`')

# A prose line reference such as "at line 3738" or "lines 657 through 661".
PROSE_LINE = re.compile(
    r'\b(?:at\s+)?lines?\s+\d{2,5}(?:\s*(?:-|through|to|and)\s*\d{2,5})?\b',
    re.IGNORECASE,
)

BACKTICK_SPAN = re.compile(r'`[^`]+`')
IDENTIFIER = re.compile(r'[A-Za-z_][A-Za-z0-9_]{2,}')
SENTENCE_BREAK = re.compile(r'(?<=[.!?])\s+')

errors = []
warnings = []


def report_error(path, lineno, message, detail=''):
    errors.append((path, lineno, message, detail))


def report_warning(path, lineno, message, detail=''):
    warnings.append((path, lineno, message, detail))


def prose_paragraphs(path):
    """Yield (text, linenos) for every paragraph outside a fenced code block.

    Captured command output lives inside fences and is never rewritten, so the
    checker must not read it. An unbalanced fence is itself an error, because
    it makes every fence-aware tool disagree about what is prose.

    Paragraphs matter because most labs are hard wrapped at eighty columns, so
    one sentence, and therefore one citation and the name that anchors it,
    routinely spans several lines.
    """
    fence = None
    block = []
    lines = open(path, errors='replace').read().split('\n')

    for i, text in enumerate(lines, 1):
        stripped = text.strip()
        marker = re.match(r'^(`{3,}|~{3,})', stripped)
        if marker:
            token = marker.group(1)
            if fence is None:
                if block:
                    yield block
                    block = []
                fence = token[0] * len(token)
                continue
            if stripped[0] == fence[0] and len(token) >= len(fence) \
                    and not stripped[len(token):].strip():
                fence = None
                continue
        if fence is not None:
            continue
        if not stripped:
            if block:
                yield block
                block = []
            continue
        block.append((i, text))

    if block:
        yield block
    if fence is not None:
        report_error(path, len(lines), 'unbalanced fenced code block',
                     'a fence is opened and never closed, so prose and captured output cannot be told apart')


def sentence_around(text, index):
    """Return the sentence of `text` containing the character at `index`.

    Backtick spans are blanked before splitting so that a period inside a
    quoted file name or statement does not look like a sentence end.
    """
    protected = list(text)
    for span in BACKTICK_SPAN.finditer(text):
        for i in range(span.start(), span.end()):
            if protected[i] in '.!?':
                protected[i] = ' '
    protected = ''.join(protected)

    start = 0
    for gap in SENTENCE_BREAK.finditer(protected):
        if gap.end() > index:
            break
        start = gap.end()
    end = len(text)
    for gap in SENTENCE_BREAK.finditer(protected):
        if gap.start() > index:
            end = gap.start()
            break
    return text[start:end]


def identifiers_in(sentence, exclude):
    """Backticked identifiers a sentence offers as the anchor for a citation.

    A span holding a slash is a path or a command line, not an anchor. Anchors
    are function names, structure names, macros, schema columns, and quoted
    statements, none of which contain one.
    """
    names = []
    for span in BACKTICK_SPAN.finditer(sentence):
        body = span.group(0)[1:-1]
        if body in exclude or '/' in body:
            continue
        for name in IDENTIFIER.findall(body):
            if name not in exclude:
                names.append(name)
    return names


source_cache = {}


def source_text(rel_path):
    if rel_path not in source_cache:
        full = os.path.join(ovs_src, rel_path)
        try:
            source_cache[rel_path] = open(full, errors='replace').read()
        except OSError:
            source_cache[rel_path] = None
    return source_cache[rel_path]


def check_file(path):
    if not path.endswith('.md') or not os.path.isfile(path):
        return

    for block in prose_paragraphs(path):
        linenos = [n for n, _ in block]
        text = '\n'.join(t for _, t in block)

        def line_of(offset):
            return linenos[min(text.count('\n', 0, offset), len(linenos) - 1)]

        for match in LINE_CITE.finditer(text):
            report_error(path, line_of(match.start()), 'citation carries a line number',
                         '%s:%s, name the function, structure, macro, or column instead'
                         % (match.group('path'), match.group('line')))

        for match in PROSE_LINE.finditer(text):
            report_error(path, line_of(match.start()), 'prose refers to a line number',
                         '"%s", quote the statement or name its enclosing object instead'
                         % ' '.join(match.group(0).split()))

        for match in PATH_CITE.finditer(text):
            lineno = line_of(match.start())
            rel = match.group('path')

            # A path that resolves inside this repository is a curriculum
            # cross-reference, not a claim about the OVS source. Try it
            # relative to the repo root, then relative to the citing file's
            # own directory, so a lab's sibling lab.sh is recognized without
            # forcing every cross-reference to be repo-root-relative.
            if os.path.exists(os.path.join(repo_root, rel)):
                continue
            if os.path.exists(os.path.join(os.path.dirname(path), rel)):
                continue

            if rel.startswith('/'):
                report_error(path, lineno, 'absolute source path',
                             '%s, use a path relative to the OVS tree' % rel)
                continue
            # A bare file name is unfollowable unless the file really does sit
            # at the top of the OVS tree, as configure.ac and boot.sh do.
            if '/' not in rel and have_tree and source_text(rel) is None:
                report_error(path, lineno, 'source path has no directory',
                             '%s, give the path relative to the OVS tree' % rel)
                continue
            if have_tree and source_text(rel) is None:
                report_error(path, lineno, 'source path not found in the OVS tree',
                             '%s is not present under %s' % (rel, ovs_src))
                continue

            sentence = sentence_around(text, match.start())
            names = identifiers_in(sentence, exclude={rel})
            # Documentation is anchored by a section title, which reads better
            # in quotation marks than in backticks.
            if rel.endswith('.rst'):
                names += [' '.join(q.split())
                          for q in re.findall(r'"([^"]{3,80})"', sentence)]
            if not names:
                report_warning(path, lineno, 'file cited with no named object',
                               '%s, correct only when the whole file is the subject' % rel)
                continue

            if have_tree:
                body = source_text(rel)
                found = [n for n in names
                         if re.search(r'\b%s\b' % re.escape(n), body)]
                if not found:
                    report_error(path, lineno, 'named object not found in the cited file',
                                 'none of %s appear in %s'
                                 % (', '.join(sorted(set(names))[:6]), rel))


def resolve_c(lines, target):
    """Name the object at `target` in a C source or header.

    Open vSwitch style makes this reliable: a function body opens with a brace
    in column zero and closes with a brace in column zero, and the name sits on
    the line above the opening brace.
    """
    best = None
    i = 0
    while i < len(lines):
        if lines[i] == '{':
            name = None
            start = None
            for j in range(i - 1, max(-1, i - 8), -1):
                header = re.match(r'^([A-Za-z_]\w*)\s*\(', lines[j])
                if header:
                    name = header.group(1)
                    start = j + 1
                    break
                if not lines[j].strip():
                    break
            if name:
                end = i + 1
                while end < len(lines) and lines[end] != '}':
                    end += 1
                if start <= target <= end + 1:
                    return 'function', '%s()' % name, start, end + 1
                i = end
        i += 1

    patterns = [
        (re.compile(r'^(?:typedef\s+)?(struct|enum|union)\s+([A-Za-z_]\w*)'), 'type'),
        (re.compile(r'^#define\s+([A-Za-z_]\w*)'), 'macro'),
    ]
    for i in range(min(target, len(lines)) - 1, -1, -1):
        for pattern, kind in patterns:
            found = pattern.match(lines[i])
            if found:
                groups = found.groups()
                label = ('%s %s' % groups) if len(groups) == 2 else groups[0]
                return kind, label, i + 1, None
    return None, None, None, None


def resolve_xml(lines, target):
    """Name the schema table, group, and column that contain a line."""
    stack = []
    for i in range(min(target, len(lines))):
        for found in re.finditer(r'<(table|column|group)\b([^>]*)>', lines[i]):
            attrs = found.group(2)
            if attrs.rstrip().endswith('/'):
                continue
            name = re.search(r'name="([^"]+)"', attrs) or re.search(r'title="([^"]+)"', attrs)
            stack.append((found.group(1), name.group(1) if name else '?'))
        for _ in re.finditer(r'</(table|column|group)>', lines[i]):
            if stack:
                stack.pop()
    if not stack:
        return None, None, None, None
    label = ', '.join('%s %s' % pair for pair in stack)
    return 'schema', label, None, None


def resolve_m4(lines, target):
    """Name the autoconf macro that contains a line."""
    for i in range(min(target, len(lines)) - 1, -1, -1):
        found = re.match(r'^AC_DEFUN\(\[([A-Za-z_]\w*)\]', lines[i])
        if found:
            return 'macro', found.group(1), i + 1, None
    return None, None, None, None


def resolve_at(lines, target):
    for i in range(min(target, len(lines)) - 1, -1, -1):
        found = re.match(r'^AT_SETUP\(\[(.+?)\]\)', lines[i])
        if found:
            return 'test', found.group(1), i + 1, None
    return None, None, None, None


def resolve_rst(lines, target):
    for i in range(min(target, len(lines)) - 1, 0, -1):
        if re.match(r'^[-=~^"#*+]{3,}\s*$', lines[i]) and lines[i - 1].strip():
            return 'section', lines[i - 1].strip(), i, None
    return None, None, None, None


def resolve(spec):
    if ':' not in spec:
        print('Usage: scripts/check-source-citations.sh --resolve PATH:LINE')
        return 1
    rel, _, number = spec.rpartition(':')
    if not number.isdigit():
        print('Usage: scripts/check-source-citations.sh --resolve PATH:LINE')
        return 1
    target = int(number)
    full = os.path.join(ovs_src, rel) if not os.path.isabs(rel) else rel
    if not os.path.isfile(full):
        print('Not found: %s' % full)
        return 1

    lines = open(full, errors='replace').read().split('\n')
    if rel.endswith('.xml'):
        kind, label, start, end = resolve_xml(lines, target)
    elif rel.endswith('.at'):
        kind, label, start, end = resolve_at(lines, target)
    elif rel.endswith('.rst'):
        kind, label, start, end = resolve_rst(lines, target)
    elif rel.endswith('.m4') or rel.endswith('.ac'):
        kind, label, start, end = resolve_m4(lines, target)
    else:
        kind, label, start, end = resolve_c(lines, target)

    if not kind:
        print('No enclosing object found at %s:%d' % (rel, target))
        return 1

    span = ''
    if start and end:
        span = ' (lines %d to %d)' % (start, end)
    elif start:
        span = ' (line %d)' % start
    print('%-8s %s   in %s%s' % (kind, label, rel, span))
    print('cited line %d reads: %s' % (target, lines[target - 1].strip()
                                       if target <= len(lines) else ''))
    return 0


if mode == 'resolve':
    sys.exit(resolve(targets[0] if targets else ''))

for target in targets:
    check_file(target)

for path, lineno, message, detail in warnings:
    print('warning: %s:%d %s' % (path, lineno, message))
    if detail:
        print('         %s' % detail)

for path, lineno, message, detail in errors:
    print('%s:%d %s' % (path, lineno, message))
    if detail:
        print('    %s' % detail)

if errors:
    print('')
    print('Source citations must name the object, then the file, with no line')
    print('number. See the citation rules in CLAUDE.md.')
    sys.exit(1)

sys.exit(0)
PYTHON_PROGRAM
