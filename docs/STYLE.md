---
orphan: true
---

# Documentation style

These rules apply to every page under `docs/` and to `README.md`. They exist
because the docs are dense and long, and a reader skims them at 2 a.m. while
something is broken.

`tools/check_docs_style.py` enforces the mechanical parts. Run it with
`make check-docs-style`, or let `make check` run it.

## Sentences

- Maximum 20 words. Split the sentence instead of stretching it.
- One idea per sentence. A second idea needs a second sentence.
- Active voice. "The server escapes the value", not "the value is escaped".
- Verbs, not nouns. "Configure the app", not "the configuration of the app".
- No filler. Delete "in order to", "it should be noted", "please be aware",
  "simply", "just" and "basically". Say the thing.
- Front-load the answer. The first sentence of a section states what the
  section is for.

## Punctuation

- No em dashes and no en dashes. Use a period, a comma, a colon, parentheses,
  or a hyphen.
- No semicolons in prose. Two sentences read faster.
- Parentheses carry an aside. Do not hide the main clause there.

## Voice

- Second person. "You run the binary", not "the user runs the binary".
- Plain verbs and concrete nouns. If a term has a definition, link it once and
  then use the term.
- State the limit, then the workaround. Do not soften a limitation, and do not
  apologize for it either. Most limits in Bialet are choices.
- No marketing adjectives: no "seamless", "powerful", "robust", "effortless".

## Structure

- One page answers one question. If a page needs two, split it.
- Code before prose. Show the thing, then explain what to notice.
- A paragraph holds 2 to 4 lines. Longer is a wall.
- Use `Pitfall` callouts for mistakes a reader will actually make. Quote the
  real error message when there is one.
- Link to the page that owns a topic instead of repeating it.

## Code and comments

- Comments explain why, not what. The code already says what.
- One comment per non-obvious decision. No banner comments.
- Quote literals exactly, including error text. A paraphrased error message
  does not match what the reader sees.

## Review

When you edit a page, run the checker before committing. If a violation is
genuinely unavoidable, do not silence the rule: rewrite the sentence.
