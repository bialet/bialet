#!/usr/bin/env python3
"""Documentation style gate for docs/ and README.md.

Checks the rules in docs/STYLE.md that a machine can check:

  dash        em dash or en dash anywhere in prose
  filler      a banned phrase ("in order to", "simply", ...)
  long        a sentence with more than --max-sentence words

Files that are already clean must stay clean. Files that are not yet clean are
listed in docs/style_baseline.json with the number of violations they have
today; the gate fails when a file goes over its baseline. That is a ratchet:
the counts can only go down, and a fixed file drops out of the baseline.

Usage:
  python3 tools/check_docs_style.py
  python3 tools/check_docs_style.py --stats
  python3 tools/check_docs_style.py --update-baseline
  python3 tools/check_docs_style.py --max-sentence 20

Exit status is 1 on a new violation, 0 otherwise.
"""

import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DOCS_DIR = ROOT / "docs"
BASELINE_PATH = DOCS_DIR / "style_baseline.json"

# Directories under docs/ that are not prose: example apps, RST templates for
# Sphinx, generated output, and the blog's own drafts.
SKIP_DIRS = {"examples", "_templates", "_static", "__pycache__", "todo", "blog"}

DASHES = ("\u2014", "\u2013")

# Kept short on purpose: every entry is a phrase that costs words and says
# nothing. "just" and "very" are too common in legitimate text to gate, so the
# checker only reports them with --stats.
BANNED_PHRASES = {
    "in order to": "write 'to'",
    "it should be noted": "delete the phrase",
    "it is important to note": "delete the phrase",
    "please be aware": "delete the phrase",
    "please note that": "delete the phrase",
    "it is worth noting": "delete the phrase",
    "simply": "delete the word",
    "seamless": "say what it does",
    "seamlessly": "say how it works",
    "robust": "say what it survives",
    "powerful": "say what it can do",
    "effortless": "say what the user does",
    "leverage": "write 'use'",
    "utilize": "write 'use'",
    "delve": "write 'look at'",
}

WORD_RE = re.compile(r"[A-Za-z0-9][\w'.,%-]*")
INLINE_CODE_RE = re.compile(r"`[^`]*`")
LINK_RE = re.compile(r"!?\[[^\]]*\]\([^)]*\)")
URL_RE = re.compile(r"<?https?://[^\s>)]+>?")
HTML_COMMENT_RE = re.compile(r"<!--.*?-->", re.DOTALL)


def prose_segments(text):
    """Yield (line_number, prose) for text outside fenced code and directives.

    Only prose is checked. Code blocks, tables, RST directives and headings are
    exempt because their line structure is not a sentence.
    """
    in_fence = False
    fence_markers = ("```", "~~~")
    for number, raw in enumerate(text.splitlines(), start=1):
        line = raw.rstrip()
        stripped = line.strip()

        if stripped.startswith(fence_markers):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        if not stripped:
            continue
        if stripped.startswith("#"):
            continue
        if stripped.startswith("|"):
            continue
        if stripped.startswith(":"):
            # Directive options such as ":class: tip".
            continue
        if stripped.startswith(".."):
            continue
        if stripped.startswith("{{") and "release_" in stripped:
            continue
        if stripped.startswith("<"):
            # Raw HTML blocks (badges, banners, embedded SVG) are markup, not
            # prose, and their line breaks do not follow sentence rules.
            continue
        if stripped.startswith("```{") or stripped.startswith(":::"):
            continue
        if '="' in stripped:
            # A line carrying an HTML attribute is part of a raw block.
            continue

        line = INLINE_CODE_RE.sub("code", line)
        line = LINK_RE.sub("link", line)
        line = URL_RE.sub("link", line)
        line = HTML_COMMENT_RE.sub("", line)
        line = re.sub(r"^[\s>*\-+]+\s*", "", line)
        line = line.replace("**", "").replace("_", "")
        line = re.sub(r"\{#[^}]*\}", "", line)
        if line.strip():
            yield number, line


def sentences(prose):
    """Split prose into sentences on . ! ? followed by a space."""
    parts = re.split(r"(?<=[.!?])\s+", prose)
    for part in parts:
        part = part.strip()
        if part and re.search(r"[A-Za-z]", part):
            yield part


def check_file(path, max_sentence):
    """Return {kind: count} plus a list of human-readable findings."""
    text = path.read_text(encoding="utf-8")
    findings = []
    counts = {"dash": 0, "filler": 0, "long": 0}

    for dash in DASHES:
        count = text.count(dash)
        if count:
            counts["dash"] += count
            findings.append(f"dash: {count} em/en dash(es)")

    lowered = text.lower()
    for phrase, advice in BANNED_PHRASES.items():
        count = lowered.count(phrase)
        if count:
            counts["filler"] += count
            findings.append(f"filler: '{phrase}' x{count} ({advice})")

    for number, prose in prose_segments(text):
        for sentence in sentences(prose):
            words = WORD_RE.findall(sentence)
            if len(words) > max_sentence:
                counts["long"] += 1
                findings.append(
                    f"long: {len(words)} words at line {number}: {sentence[:90]}"
                )

    return counts, findings


def collect_files():
    files = []
    for name in ("README.md", "CONTRIBUTING.md"):
        path = ROOT / name
        if path.exists():
            files.append(path)
    for path in sorted(DOCS_DIR.rglob("*")):
        if path.suffix not in {".md", ".rst"}:
            continue
        if SKIP_DIRS & set(path.relative_to(DOCS_DIR).parts):
            continue
        # STYLE.md quotes the banned phrases and the rules themselves; checking
        # it against its own list is noise.
        if path.name == "STYLE.md":
            continue
        files.append(path)
    return files


def rel(path):
    return str(path.relative_to(ROOT))


def main():
    parser = argparse.ArgumentParser(description="Check docs prose style.")
    parser.add_argument("--max-sentence", type=int, default=20)
    parser.add_argument("--stats", action="store_true",
                        help="print per-file totals, including soft words")
    parser.add_argument("--update-baseline", action="store_true",
                        help="record current counts as the allowed maximum")
    args = parser.parse_args()

    baseline = {}
    if BASELINE_PATH.exists():
        baseline = json.loads(BASELINE_PATH.read_text(encoding="utf-8"))
    allowed = baseline.get("files", {})

    results = {}
    violations = []
    for path in collect_files():
        counts, findings = check_file(path, args.max_sentence)
        name = rel(path)
        if not any(counts.values()):
            continue
        results[name] = counts
        limit = allowed.get(name, {"dash": 0, "filler": 0, "long": 0})
        over = {k: counts[k] - limit.get(k, 0) for k in counts}
        if any(v > 0 for v in over.values()):
            violations.append((name, findings, over))

    if args.stats:
        total = {"dash": 0, "filler": 0, "long": 0}
        for counts in results.values():
            for key, value in counts.items():
                total[key] += value
        for name in sorted(results):
            counts = results[name]
            print(f"{counts['dash']:5d} {counts['filler']:5d} "
                  f"{counts['long']:5d}  {name}")
        print(f"{total['dash']:5d} {total['filler']:5d} {total['long']:5d}  (total)")

    if args.update_baseline:
        payload = {
            "_comment": "Generated by tools/check_docs_style.py "
                        "--update-baseline. Counts may only go down.",
            "max_sentence": args.max_sentence,
            "files": {name: counts for name, counts in sorted(results.items())},
        }
        BASELINE_PATH.write_text(
            json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8"
        )
        print(f"wrote {rel(BASELINE_PATH)} with {len(results)} file(s)")
        return 0

    if not violations:
        print(f"docs style: ok ({len(results)} file(s) with known debt)")
        return 0

    for name, findings, over in violations:
        print(f"\n{name}")
        for kind, amount in over.items():
            if amount > 0:
                print(f"  {kind}: {amount} over baseline")
        for finding in findings:
            print(f"    {finding}")
    print("\ndocs style: failed. See docs/STYLE.md.")
    return 1


if __name__ == "__main__":
    sys.exit(main())
