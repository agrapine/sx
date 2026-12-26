#!/usr/bin/env python3
"""Choose the examples that the test gate runs for a change.

Usage:
  python3 tests/example_reach.py --list FILE [--base REF]
  python3 tests/example_reach.py --self-test

The change is the difference between the checkout and its merge base with REF.
When the change can reach a part of the examples only, FILE gets the path of
each of them, one on a line. Else every example must run and FILE is not written.

A file uses each file and folder that it names: in an import, a C import, a C
include, or any other string. A comment of an SX source names nothing. A name
counts for all three places where the compiler looks: next to the file, in the
checkout and in the library. It counts under each condition and when no such
file exists, so that a deleted file and a file that hides another one reach the
same examples.
"""

import argparse
import os
import posixpath
import re
import subprocess
import sys
import tempfile
import unittest
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ("library", "examples", "compiler")
# Folders where an untracked file is a part of the change.
WATCHED = SOURCES + ("bootstrap", "scripts", "tests")
# Benchmarks, and checks on a phone, in a browser or on a compositor, which no
# example run uses.
APART = ("tests/android_", "tests/bench_", "tests/browser/", "tests/ios_", "tests/linux_web_pages.sh")
SNAPSHOTS = (".exit", ".stdout", ".stderr", ".ir", ".build")
IMPORT = re.compile(r'@import\s*"([^"\n]*)"')
# The strings of an SX source, which can hold a `//`, and its comments.
STRING_OR_COMMENT = re.compile(r"""
    @string\b [ \t]* (?P<end>\w+) [^\n]* \n .*? ^(?P=end)\b
  | \\\\ [^\n]*
  | " (?: \\. | [^"\\] )* "
  | ' (?: \\. | [^'\\] )* '
  | (?P<comment> // [^\n]* )
""", re.VERBOSE | re.MULTILINE | re.DOTALL)
ESCAPE = re.compile(r"\\.?")
PATH_LIKE = re.compile(r"[\w@.+/-]+")


def git(root, *args):
    out = subprocess.run(["git", "-C", root, *args], check=True, stdout=subprocess.PIPE).stdout
    return [os.fsdecode(name) for name in out.split(b"\0") if name]


def changed_files(root, base):
    """The files that differ from the merge base, or None without a merge base."""
    found = subprocess.run(["git", "-C", root, "merge-base", base, "HEAD"],
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    if found.returncode != 0:
        return None
    return sorted(git(root, "diff", "--name-only", "--no-renames", "-z", found.stdout.strip())
                  + git(root, "ls-files", "--others", "--exclude-standard", "-z", "--", *WATCHED))


def is_example(path):
    parts = path.split("/")
    return len(parts) == 3 and parts[0] == "examples" and parts[1] != "expected" and path.endswith(".sx")


def example_of_snapshot(path):
    """The example that `path` is a snapshot or the manifest of, or None."""
    stem, ext = posixpath.splitext(path)
    parts = stem.split("/")
    if len(parts) == 4 and parts[0] == "examples" and parts[2] == "expected" and ext in SNAPSHOTS:
        return f"examples/{parts[1]}/{parts[3]}.sx"
    return None


def package(path):
    """The vendored package of `path`, or None. Its C sources find each other through include paths."""
    parts = path.split("/")
    return "/".join(parts[:3]) if parts[:2] == ["library", "vendors"] and len(parts) > 3 else None


def without_comments(text):
    """The SX source `text` without its comments."""
    return STRING_OR_COMMENT.sub(lambda found: "" if found["comment"] else found[0], text)


def strings(text):
    """What can be a path in `text`: a string of one word, and each word with a slash of any other string."""
    found = set()
    for line in text.split("\n"):
        # A quote inside a string, or in a comment of a C source, moves the strings by one piece, so every piece counts.
        pieces = line.split('"')[1:]
        if line.lstrip().startswith("\\\\"):
            pieces.append(line)
        for piece in pieces:
            words = PATH_LIKE.findall(ESCAPE.sub(" ", piece))
            found.update(word for word in words if len(words) == 1 or "/" in word)
    # A word with `//` is a part of a URL.
    return {word.removeprefix("-I") for word in found if "//" not in word and any(c.isalnum() for c in word)}


def places(source, name):
    """Where the compiler looks for `name` from `source`, as paths of the checkout."""
    found = {posixpath.normpath(posixpath.join(base, name)) for base in (posixpath.dirname(source), "", "library")}
    return {path for path in found if not path.startswith(("/", "../")) and path not in (".", "..")}


class Tree:
    """The sources of a checkout, and those that import or otherwise name each path."""

    def __init__(self, root):
        listed = git(root, "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--", *SOURCES)
        self.files = {path for path in listed if os.path.isfile(os.path.join(root, path))}
        self.examples = {path for path in self.files if is_example(path)}
        self.named = defaultdict(set)
        self.imported = defaultdict(set)
        for path in self.files:
            if example_of_snapshot(path):
                continue
            data = Path(root, path).read_bytes()
            if b"\0" in data:
                continue
            text = data.decode("utf-8", "surrogateescape")
            if path.endswith(".sx"):
                text = without_comments(text)
            imports = set(IMPORT.findall(text))
            for name in imports:
                for place in places(path, name):
                    self.imported[place].add(path)
            names = strings(text) - imports
            if path.startswith("library/") and not path.endswith(".test.sx"):
                # A module uses another one by an import alone. The name of one in a string is text that it writes.
                names = {name for name in names if not name.endswith(".sx")}
            for name in names:
                for place in places(path, name):
                    # A top-level folder in a compiler source is a search path or a word, not a file that it uses.
                    if "/" in place or not path.startswith("compiler/"):
                        self.named[place].add(path)
                        self.named[package(place) or place].add(path)

    def users(self, path):
        """Each source that names `path`, a folder above it, or a file of its vendored package."""
        found = set(self.named.get(package(path), ()))
        if path.endswith(".sx"):
            # An import of a folder loads the modules in it. An import of `x` is an error
            # when both the folder `x` and the file `x.sx` exist.
            for name in (path, posixpath.dirname(path), path[: -len(".sx")]):
                found |= self.imported.get(name, set())
        while path:
            found |= self.named.get(path, set())
            path = posixpath.dirname(path)
        return found

    def reached(self, path):
        """Each source that uses `path`, directly or through other sources."""
        found = set()
        todo = [path]
        while todo:
            new = self.users(todo.pop()) - found
            found |= new
            todo += new
        return found


def choose(changed, tree):
    """The examples that `changed` can reach, or None for all of them, and the reason."""
    if changed is None:
        return None, "the checkout has no merge base to compare with"
    if not changed:
        return None, "the checkout has no difference from the merge base"
    chosen = set()
    for path in changed:
        example = example_of_snapshot(path)
        if example:
            chosen.add(example)
            continue
        if path.startswith(APART):
            continue
        if path.split("/")[0] not in SOURCES and not path.endswith(".md"):
            return None, f"no rule tells what {path} can reach"
        reached = tree.reached(path)
        if any(user.startswith("compiler/") for user in reached | {path}):
            return None, f"the compiler uses {path}"
        # A module or a text that no source names has no user. Any other file is there for a user.
        if package(path) not in tree.named if package(path) else not reached and not path.endswith((".sx", ".md")):
            return None, f"no source names {path}"
        chosen |= reached | {path}
    return sorted(chosen & tree.examples), f"which the change can reach, files changed: {len(changed)}"


def write_choice(root, base, output):
    """Write the choice to `output` and give the line that reports it."""
    tree = Tree(root)
    changed = changed_files(root, base)
    chosen, reason = choose(changed, tree)
    count = len(tree.examples)
    if chosen is not None:
        Path(output).write_text("".join(f"{path}\n" for path in chosen))
    return f"=== examples: {count if chosen is None else len(chosen)} of {count}, {reason} ==="


FIXTURE = {
    "compiler/driver/main.sx": '@import "modules/std/slice.sx";\nshim :: "vendors/shim/shim.c";\n',
    "library/modules/std/slice.sx": '@import "modules/std/mem.sx";\n',
    "library/modules/std/mem.sx": 'line :: "@import \\"modules/std/rpc.sx\\";";\n',
    "library/modules/std/rpc.sx": "",
    "library/modules/std/mem.test.sx": '@import "modules/std/mem.sx";\n',
    "library/modules/ui.sx": '@import "modules/ui/view.sx";\n@import "modules/ui/text.sx";\n',
    "library/modules/ui/view.sx": "",
    "library/modules/ui/text.sx": 'inline if @host.os == .linux { @import "linux_text.sx"; }\n',
    "library/modules/ui/linux_text.sx": "",
    "library/modules/ui/text.test.sx": 'golden :: "expected/text.txt";\nroots :: "library/vendors";\n',
    "library/modules/ui/expected/text.txt": "",
    "library/modules/ui/table.bin": "",
    "library/vendors/shim/shim.c": "",
    "library/vendors/zip/zip.sx": 'c :: @import c { @source "c/zip.c"; };\n',
    "library/vendors/zip/c/zip.c": "#include <zip/deflate.h>\n",
    "library/vendors/zip/c/include/zip/deflate.h": "",
    "examples/basic/plain.sx": '@import "modules/std/slice.sx";\n',
    "examples/basic/expected/plain.stdout": "",
    "examples/basic/whole.sx": 'parts :: @import "folder";\n',
    "examples/basic/folder/part.sx": "",
    "examples/basic/c.sx": '@import c { @source "c.c"; };\n',
    "examples/basic/c.c": '#include "c.h"\n',
    "examples/basic/c.h": "",
    "examples/ui/view.sx": '@import "modules/ui/view.sx";\n',
    "examples/ui/all.sx": '@import "modules/ui.sx";\n',
    "examples/ui/font.sx": 'font := load(concat("examples/ui/fonts/", name));\n',
    "examples/ui/fonts/a.ttf": "",
    "examples/ui/zip.sx": '@import "vendors/zip/zip.sx";\n',
    "docs/ui.md": "",
    "tests/run_all.sh": "",
}
EVERY = "every example"


class Choice(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = scratch.name
        self.write(FIXTURE)
        git(self.root, "init", "-q")
        self.commit()
        git(self.root, "update-ref", "refs/remotes/origin/master", "HEAD")

    def write(self, files):
        for path, text in files.items():
            place = Path(self.root, path)
            if text is None:
                place.unlink()
            else:
                place.parent.mkdir(parents=True, exist_ok=True)
                place.write_text(text)

    def commit(self):
        git(self.root, "add", "-A")
        git(self.root, "-c", "user.name=t", "-c", "user.email=t", "-c", "commit.gpgsign=false", "commit", "-qm", "t")

    def chosen(self, base="refs/remotes/origin/master"):
        found, self.reason = choose(changed_files(self.root, base), Tree(self.root))
        return EVERY if found is None else [path.removeprefix("examples/") for path in found]

    def after(self, *paths, text="// changed\n"):
        """The choice for a commit that writes `text` to `paths` on the fixture."""
        git(self.root, "reset", "-q", "--hard", "refs/remotes/origin/master")
        self.write(dict.fromkeys(paths, text))
        self.commit()
        return self.chosen()

    def test_a_module_reaches_its_importers_through_other_modules_and_conditions(self):
        self.assertEqual(self.after("library/modules/ui/view.sx"), ["ui/all.sx", "ui/view.sx"])
        self.assertEqual(self.after("library/modules/ui/linux_text.sx"), ["ui/all.sx"])
        self.assertEqual(self.after("library/modules/std/mem.test.sx"), [])

    def test_an_example_owns_its_snapshots_and_the_files_that_it_names(self):
        self.assertEqual(self.after("examples/basic/plain.sx"), ["basic/plain.sx"])
        self.assertEqual(self.after("examples/basic/expected/plain.stdout"), ["basic/plain.sx"])
        self.assertEqual(self.after("examples/basic/expected/plain.build"), ["basic/plain.sx"])
        self.assertEqual(self.after("examples/basic/folder/part.sx"), ["basic/whole.sx"])
        self.assertEqual(self.after("examples/basic/c.h"), ["basic/c.sx"])
        self.assertEqual(self.after("examples/ui/fonts/a.ttf"), ["ui/font.sx"])

    def test_a_vendored_file_reaches_the_users_of_its_package(self):
        self.assertEqual(self.after("library/vendors/zip/c/include/zip/deflate.h"), ["ui/zip.sx"])

    def test_a_part_of_the_compiler_reaches_every_example(self):
        for path in ("compiler/driver/main.sx", "library/modules/std/mem.sx", "library/vendors/shim/shim.c"):
            self.assertEqual(self.after(path), EVERY, path)
            self.assertIn(path, self.reason)

    def test_a_module_that_the_compiler_only_writes_the_name_of_is_no_part_of_it(self):
        self.assertEqual(self.after("library/modules/std/rpc.sx"), [])

    def test_a_comment_names_no_file_and_a_string_can_hold_two_slashes(self):
        self.write({
            "examples/ui/quoted.sx": '// The app has `@import "modules/ui/view.sx"`.\n@import "modules/std/slice.sx";\n',
            "examples/ui/slashes.sx": 'url :: "http://sx"; view :: @import "modules/ui/view.sx";\n',
            "examples/ui/lines.sx": 'text :: \\\\it\'s // a "\n;\n@import "modules/ui/view.sx"; // it\'s\n',
            "examples/ui/raw.sx": 'text :: @string END\n// "\nEND;\nquote :: \'"\'; @import "modules/ui/view.sx";\n',
        })
        self.commit()
        tree = Tree(self.root)
        self.assertEqual(choose(["library/modules/ui/view.sx"], tree)[0],
                         [f"examples/ui/{name}.sx" for name in ("all", "lines", "raw", "slashes", "view")])

    def test_docs_reach_no_example(self):
        self.assertEqual(self.after("docs/ui.md"), [])

    def test_a_benchmark_or_a_check_on_a_device_reaches_no_example(self):
        self.assertEqual(self.after("tests/bench_ui.sx", "tests/ios_keyboard.sh", "tests/browser/platform.mjs"), [])

    def test_a_file_without_a_rule_reaches_every_example(self):
        for path in ("tests/run_all.sh", "new.txt", "library/modules/ui/table.bin", "library/vendors/new/new.h",
                     "examples/basic/folder/table.bin"):
            self.assertEqual(self.after(path, "docs/ui.md"), EVERY, path)
            self.assertIn(path, self.reason)
        self.assertEqual(self.after("library/modules/ui/expected/text.txt"), [])

    def test_a_file_that_goes_or_hides_another_reaches_those_that_name_it(self):
        self.assertEqual(self.after("library/modules/ui/view.sx", text=None), ["ui/all.sx", "ui/view.sx"])
        self.assertEqual(self.after("examples/ui/modules/ui/view.sx"), ["ui/view.sx"])
        self.assertEqual(self.after("examples/basic/folder.sx"), ["basic/folder.sx", "basic/whole.sx"])

    def test_the_change_starts_at_the_merge_base(self):
        self.assertEqual(self.chosen(), EVERY)
        self.assertEqual(self.chosen(base="refs/remotes/origin/none"), EVERY)
        self.after("library/modules/ui/linux_text.sx")
        git(self.root, "update-ref", "refs/remotes/origin/master", "HEAD")
        git(self.root, "reset", "-q", "--hard", "HEAD~1")
        self.write({"docs/ui.md": "changed\n"})
        self.commit()
        self.assertEqual(self.chosen(), [])
        self.write({"library/modules/ui/linux_text.sx": "// not committed\n", "examples/basic/new.sx": ""})
        self.assertEqual(self.chosen(), ["basic/new.sx", "ui/all.sx"])

    def test_the_list_is_absent_when_every_example_must_run(self):
        output = Path(self.root, ".git", "examples")
        self.assertIn(" 7 of 7,", write_choice(self.root, "refs/remotes/origin/master", output))
        self.assertFalse(output.exists())
        self.after("library/modules/ui/linux_text.sx")
        self.assertIn(" 1 of 7,", write_choice(self.root, "refs/remotes/origin/master", output))
        self.assertEqual(output.read_text(), "examples/ui/all.sx\n")

    def test_the_modules_that_the_compiler_adds_to_each_program_reach_every_example(self):
        tree = Tree(str(ROOT))
        for path in ("library/modules/std/slice.sx", "library/modules/std/core.sx", "library/modules/build.sx",
                     "library/vendors/sx_fiber_runtime/sx_fiber.c"):
            self.assertIsNone(choose([path], tree)[0], path)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--base", default="refs/remotes/origin/master", help="the reviewed state that the change starts from")
    ap.add_argument("--list", metavar="FILE", help="write the chosen examples to FILE, unless every example must run")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args()
    if args.self_test:
        return 0 if unittest.main(argv=[sys.argv[0]], exit=False).result.wasSuccessful() else 1
    if not args.list:
        ap.error("--list or --self-test is required")
    print(write_choice(str(ROOT), args.base, args.list))
    return 0


if __name__ == "__main__":
    sys.exit(main())
