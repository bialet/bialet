# AI Coding Prompt

Building a Bialet project with Claude, ChatGPT, Cursor, or any other AI
coding tool? Copy the prompt below and paste it in before you describe what
you want to build. It teaches the assistant Bialet's conventions — routing,
templates, the database API, and project structure — so it writes idiomatic
`.wren` code from the first response instead of guessing.

```{admonition} How to use it
:class: tip

1. Copy **Part 1** below.
2. Paste it as the first message in a new chat (or as a system/project prompt).
3. Follow it with what you want to build, e.g. "Build a guestbook app with a
   name and message field."
4. When the task needs auth, cron, uploads, JSON endpoints or tests, paste
   **Part 2** as well — or start with the full prompt.
```

````{admonition} Using a coding agent?
:class: tip

If your agent loads skills (Claude Code, Codex, Cursor, OpenCode), install the
companion skill instead of pasting the prompt:

```bash
npx skills add bialet/skills --skill bialet-app-builder
```

It teaches the same conventions in four gated phases — static design first,
your confirmation, then the database and the logic. Use it *or* the prompt
below, not both.
````

<div class="ai-prompt-actions">
  <button type="button" class="sd-sphinx-override sd-btn sd-text-wrap sd-btn-outline-secondary" data-copy-prompt="core">
    <span data-copy-label>Copy Part 1</span>
  </button>
  <button type="button" class="sd-sphinx-override sd-btn sd-text-wrap sd-btn-outline-secondary" data-copy-prompt="full">
    <span data-copy-label>Copy the full prompt (Part 1 + 2)</span>
  </button>
</div>

<div class="copy-status" role="status" aria-live="polite"></div>

Part 1 is roughly a third shorter than the full prompt: it covers everything a
normal app needs and leaves the long tail for later.

<p>Or feed the whole site to your tool:
<a href="llms.txt">llms.txt</a> (index) and
<a href="llms-full.txt">llms-full.txt</a> (every page, plain text).</p>

---

```{literalinclude} prompt-guide.md
:language: markdown
```

(part-2)=
## Part 2 — when the task needs it

Dates, optional filters, shared logic, sessions and auth, cron, uploads,
external modules, Markdown files, JSON APIs, HTMX, a complete worked example and
the test suite. Nothing here is needed to build a CRUD page; read it when the
task calls for it.

```{literalinclude} prompt-reference.md
:language: markdown
```
