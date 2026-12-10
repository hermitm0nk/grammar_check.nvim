# grammar_check.nvim

On-demand, LLM-powered grammar and clarity checking for Neovim using free-tier models from **Google AI Studio**, **Groq**, and **OpenRouter**.

Pure Lua, zero external plugin dependencies, built on Neovim's native `vim.diagnostic`, extmarks, floating windows, and `vim.system`.

---

## Why Hotkey-Triggered Instead of Real-Time?

Free-tier cloud LLMs are a poor match for literal as-you-type checking:
- Strict RPM/RPD limits and cold-start latency cause `429` errors and stale highlights.
- Rule-based local tools (like `harper-ls` or Neovim's built-in `spell`) already handle instant typo detection better.
- Streaming every keystroke to a free API has privacy implications.

Triggering checks **on demand via hotkey** flips the trade-off:
- A few requests per writing session easily stay within free-tier quotas.
- 1–3s latency feels natural, letting you use stronger models with fewer false positives.
- You can send a full paragraph, visual selection, or whole document for cross-sentence context.
- Nothing leaves your machine unless you explicitly invoke a check.

---

## Requirements

- Neovim >= `0.10` (`vim.system`, `vim.json`, `vim.diagnostic`, extmarks)
- `curl` in `PATH`
- An API key for at least one provider:
  - `GEMINI_API_KEY` (Google AI Studio)
  - `GROQ_API_KEY` (GroqCloud)
  - `OPENROUTER_API_KEY` (OpenRouter)

---

## Installation (`vim.pack` — Neovim 0.12+)

Matches Neovim's built-in plugin manager (`:help vim.pack`), with no external plugin manager required:

```lua
vim.pack.add {
  {
    name = "grammar_check",
    src = "https://github.com/hermitm0nk/grammar_check.nvim",
  },
}

pcall(function()
  require("grammar_check").setup({
    provider = "gemini", -- "gemini" | "openrouter" | "groq"
    keys_file = "~/private/nvim-grammar-check-api-keys", -- dotenv format
    gemini = {
      bws_secret_id = nil, -- optional Bitwarden Secrets Manager UUID
      model = "gemini-2.5-flash-lite",
    },
    groq = {
      bws_secret_id = nil, -- optional Bitwarden Secrets Manager UUID
      model = "qwen/qwen3.8-27b",
      reasoning_effort = "low", -- "low" | "medium" | "high" | false
    },
    openrouter = {
      bws_secret_id = nil, -- optional Bitwarden Secrets Manager UUID
      model = "openrouter/free",
    },
    severity_filter = "all", -- "all" | "error"
    auto_review = false,     -- true: open interactive review float automatically
    timeout_ms = 30000,
    max_retries = 2,         -- retries on transient 429/502/503/504 errors
    retry_base_ms = 1000,    -- exponential backoff base (1s -> 2s -> ...)
    max_chars = 32000,
    keymaps = true,          -- false to disable defaults, or table of overrides
  })
end)
```

For local development, you can symlink the repo into Neovim's native pack directory instead of `vim.pack.add`:

```bash
mkdir -p ~/.local/share/nvim/site/pack/local/start
ln -s /path/to/grammar_check.nvim \
  ~/.local/share/nvim/site/pack/local/start/grammar_check.nvim
```

### API Key Resolution Order (Lazy & Cached)

Keys are resolved lazily on the first check and cached in memory for the Neovim session (zero startup cost):

1. `gemini.api_key` / `groq.api_key` / `openrouter.api_key` — optional string or lazy `function()`.
2. `gemini.bws_secret_id` / `groq.bws_secret_id` / `openrouter.bws_secret_id` — fetches via `bws secret get <uuid>` on first use.
3. Environment variable — `GEMINI_API_KEY`, `GROQ_API_KEY`, or `OPENROUTER_API_KEY` (e.g., via `bws run -- nvim` or your shell).
4. Dotenv `keys_file` (default `~/private/nvim-grammar-check-api-keys`, `chmod 600`; see `api-keys.example`):

   ```bash
   GEMINI_API_KEY=AIza...
   GROQ_API_KEY=gsk_...
   OPENROUTER_API_KEY=sk-or-v1-...
   ```

---

## Usage

### Keymaps & Commands

| Mode | Default Key | Command | Action |
|------|-------------|---------|--------|
| Normal | `<leader>gc` | `:GrammarCheckParagraph` | Check current paragraph |
| Visual | `<leader>gc` | `:'<,'>GrammarCheck` | Check visual selection |
| Normal | `<leader>gC` | `:GrammarCheckBuffer` | Check entire buffer |
| Normal | `<leader>gr` | `:GrammarReview` | Open interactive review session |
| Normal | `<leader>ga` | `:GrammarAccept` | Accept fix under cursor |
| — | — | `:GrammarAcceptAll` | Accept all `error`-severity fixes in buffer |
| — | — | `:GrammarEdit` | Enter a manual correction for issue under cursor |
| Normal | `<leader>gs` | `:GrammarSkip` | Dismiss issue under cursor |
| Normal | `<leader>gx` | `:GrammarClear` | Clear all grammar diagnostics in buffer |
| Normal | `]g` / `[g` | — | Jump to next / previous grammar issue |
| — | — | `:GrammarProvider [gemini\|groq\|openrouter]` | Switch active provider at runtime |
| — | — | `:GrammarModel [model_id]` | Switch active model at runtime |

### Viewing Errors & Suggestions Under Cursor

Because findings are published into Neovim's native `vim.diagnostic` namespace, you have three ways to inspect them:

- **Quick hover popup (built-in Neovim):** Place your cursor on an underlined span and press `<C-w>d` (`vim.diagnostic.open_float()`) to view `→ <suggestion> (<reason>)`.
- **Interactive diff float:** Press `<leader>gr` (`:GrammarReview`) to open the full `- original` / `+ suggestion` / reason popup at the issue closest to your cursor and act on it (`a`/`e`/`s`).
- **Buffer-wide list:** Use `vim.diagnostic.setloclist()` (e.g. `<leader>q` if mapped) or `vim.diagnostic.setqflist()` to browse all issues in a list.

### Interactive Review UI (`<leader>gr`)

Moves the main window's cursor to each issue, highlights the exact span in the buffer, and opens a compact floating window anchored near the text:

```text
╭─ Grammar (1/5) · error ───────────────────────────╮
│ - their                                           │
│ + they're                                         │
│                                                   │
│ Use the contraction of "they are".                │
╰─ [a] accept  [e] edit  [s] skip  [n/p] nav  [A] all  [q] quit ─╯
```

Keys active inside the review float:
- `a` — accept suggested fix and advance to next issue
- `e` — enter a custom manual replacement (pre-filled with suggestion) and advance
- `s` — skip (dismiss) issue and advance
- `n` / `p` — move to next / previous issue without deciding
- `A` — accept all remaining `error`-severity issues
- `q` / `<Esc>` — exit review mode (unreviewed diagnostics remain in the buffer)

Every accepted fix is a normal buffer edit and can be reverted with `u`.

---

## Design & Architecture (PRD)

### End-to-End Flow

```text
Hotkey (visual selection / current paragraph / full buffer)
   │
   ▼
[1. Scope Extraction]   Extract target lines, line range, and b:changedtick
   │
   ▼
[2. Async Provider]     vim.system(curl) with stdin headers, bounded retries (429/502/503/504), per-buffer cancel
   │
   ▼
[3. Structured Output]  JSON array of { original, suggestion, reason, severity, prefix, suffix }
   │
   ▼
[4. 3-Tier Anchoring]   Map quotes to exact (row, col, end_row, end_col) spans in Lua
   │
   ▼
[5. Extmark Store]      Track live spans via extmarks; mirror into vim.diagnostic namespace
   │
   ▼
[6. Review & Apply]     Diagnostics, cursor actions, and interactive review float
```

### Anchoring Strategy (`TextQuoteSelector`)

LLMs operate on subword tokens and reliably hallucinate UTF-8 byte/column offsets. Instead of requesting coordinates, the prompt asks for W3C Web Annotation–style context quotes:

```json
{
  "issues": [
    {
      "original": "their",
      "suggestion": "they're",
      "reason": "Use the contraction of \"they are\".",
      "severity": "error",
      "prefix": "I think that ",
      "suffix": " going to"
    }
  ]
}
```

`anchor.lua` resolves each issue to exact buffer coordinates using a 3-tier matcher over a whitespace-normalized view of the target text (with an index map back to raw `(row, col)` so hard-wrapped Markdown lines still match):

1. **Full context match:** `prefix .. original .. suffix`
2. **One-sided context match:** `prefix .. original` or `original .. suffix` (handles paragraph boundaries or minor LLM misquotes on one side)
3. **Context-scored fallback:** Find all occurrences of `original`; accept if unique, otherwise score candidates by trailing `prefix` + leading `suffix` character overlap and pick a clear winner. Drop hallucinations or unresolved ties silently.

### Live Span Tracking (Extmarks)

Once anchored, every issue is stored as a Neovim extmark (`end_row`, `end_col`) in a dedicated namespace and mirrored into `vim.diagnostic`.
- Accepting issue #1 on a line automatically shifts issue #2's columns on the same line.
- Editing text elsewhere in the buffer keeps remaining diagnostics aligned.
- Diagnostics integrate automatically with `[d`/`]d`, quickfix, Telescope, and Trouble.

### Provider Adapters, Retries & Security

- **Google AI Studio (`providers/gemini.lua`):** Calls `generateContent` with `generationConfig.responseMimeType = "application/json"`, `responseSchema` (with `propertyOrdering` so `original`/`suggestion` are generated before `prefix`/`suffix`), `temperature = 0`, `<text>`-delimited input, and skips `thought = true` reasoning parts from thinking-mode models (Gemma 4 / Gemini 2.5+).
- **Groq (`providers/groq.lua`):** Calls `/openai/v1/chat/completions` with `response_format = { type = "json_schema", json_schema = { strict = true, ... } }`, `reasoning_effort = "low"` (to minimize thinking-token overhead on reasoning models), and `max_completion_tokens`.
- **OpenRouter (`providers/openrouter.lua`):** Calls `/api/v1/chat/completions` with `response_format = { type = "json_schema", ... }`, plus a defensive fallback parser that strips markdown code fences if a `:free` model ignores `response_format`.
- **Bounded retries (`providers/init.lua`):** Retries transient HTTP `429`/`502`/`503`/`504` and transient `curl` network errors (`28`/`52`/`56`) with exponential backoff (`max_retries = 2`, `retry_base_ms = 1000`), cancelling both active jobs and pending retry timers if you re-trigger or clear.
- **No secret leakage in process lists:** API key headers are passed to `curl` only via stdin (`--config -`), never in command-line arguments or on disk.

### Module Layout

```text
api-keys.example       # Sample dotenv API keys file (copy to ~/private/nvim-grammar-check-api-keys)
lua/grammar_check/
├── init.lua           # Public API, setup(), commands, keymaps, check orchestration
├── config.lua         # Defaults, lazy cached key resolution (api_key / bws_secret_id / env / dotenv)
├── scope.lua          # Visual selection / paragraph / full buffer extraction
├── prompt.lua         # Conservative system prompt, few-shot examples & JSON schemas
├── anchor.lua         # 3-tier whitespace-aware prefix/original/suffix matcher
├── store.lua          # Extmark-backed issue store, vim.diagnostic sync, accept/edit/skip/clear
├── ui.lua             # Interactive review float with accept/edit/skip/nav actions
└── providers/
    ├── init.lua       # Async vim.system(curl) runner, retries & per-buffer job cancellation
    ├── gemini.lua     # Google AI Studio adapter (with thinking-part filtering)
    ├── groq.lua       # GroqCloud adapter (strict JSON schema + reasoning_effort)
    └── openrouter.lua # OpenRouter adapter (with markdown-fence fallback)
tests/
└── run.lua            # Headless Neovim unit tests (`nvim --headless -u NONE -l tests/run.lua`)
```

---

## Privacy Note

Free-tier endpoints on Google AI Studio, Groq, and OpenRouter may log prompts and responses for model improvement. Because this plugin only sends text when you explicitly press a hotkey, avoid running it on buffers containing secrets or private data.
