---
name: corvanib-dictionary
description: Tune Corvanib's personal dictionary from local dictation logs. Use when reviewing Corvanib dictations for recurring misheard words, names, or jargon, or when updating Corvanib's dictionary.json from dictation-log.jsonl.
---

Review Corvanib's local dictation log, identify recurring speech-recognition mishearings, get the user's approval on a concise proposal table, and apply the approved updates atomically to `dictionary.json`.

## Data paths and schemas

Corvanib keeps local data per build channel under `~/Library/Application Support`:

- **Release**: `~/Library/Application Support/Corvanib/`
- **Dev build**: `~/Library/Application Support/Corvanib (dev)/`

Inside the active folder:

- `dictation-log.jsonl` — newline-delimited JSON; each line has:
  - `timestamp`: ISO-8601 string with fractional seconds
  - `raw`: pre-dictionary, pre-cleanup ASR transcript
  - `afterDictionary`: optional string, present when the dictionary changed `raw`
  - `final`: cleaned text inserted
  - `language`, `speechModel`, `cleanupModel`: optional strings
  - `wasCleaned`: boolean
- `dictionary.json` — JSON array of `DictionaryEntry` objects:

```json
[
  {
    "caseSensitive": false,
    "enabled": true,
    "heard": "corvanib, corva nib, core vanib",
    "id": "550E8400-E29B-41D4-A716-446655440000",
    "replacement": "Corvanib"
  }
]
```

Schema rules:
- `kind` is omitted for spelling entries and set to `"snippet"` for snippet entries. Preserve every snippet entry and untouched spelling entry verbatim.
- `heard` is a comma-separated list of misheard variations (trimmed, empty items dropped, deduplicated case-insensitively).
- Replacements match whole tokens (allowing symbols like `C++` or `.NET`), longest variation first, once per span (non-cascading).
- Corvanib watches `dictionary.json` for external atomic writes and reloads automatically without restarting.

## Workflow

### 1. Locate the log and dictionary

Check both `~/Library/Application Support/Corvanib/` and `~/Library/Application Support/Corvanib (dev)/` for `dictation-log.jsonl` and `dictionary.json`.

- If both channels have a non-empty `dictation-log.jsonl` and the user did not specify which one, note each file's modification time and entry count and ask which channel to tune (offering the more recently updated one first).
- If neither folder has a non-empty `dictation-log.jsonl`, stop and tell the user to enable local dictation logging in **Corvanib Settings → Dictionary**, dictate normally for a while, and run this skill again.

### 2. Read the dictation log and current dictionary

- Read recent entries from `dictation-log.jsonl` (for large logs, start with the most recent 300–500 entries unless the user asks for a broader window; skip blank or malformed lines).
- Read `dictionary.json` if it exists; otherwise treat the current dictionary as `[]`. Record existing spelling entries (by `replacement` and `heard` variations) and keep all `"kind": "snippet"` entries untouched.

### 3. Scan the current workspace for vocabulary (optional)

If running inside a project or git repository, do a fast, lightweight scan of the repo name, `README`, package manifests (`Package.swift`, `package.json`, `Cargo.toml`, `pyproject.toml`, etc.), top-level filenames, or team/product names. Use this vocabulary to recognize domain jargon behind phonetic garbles in the log. Skip this step outside a project.

### 4. Analyze for recurring mishearings

Inspect `raw`, `afterDictionary`, and `final` across entries (and back-to-back entries) for:
- Garbled proper nouns (people, products, repos, services, places)
- Technical terms, libraries, CLI flags/tools, and acronyms
- Phonetic near-misses and split or merged compound words (e.g., `corva nib` → `Corvanib`)
- Repeated self-corrections across consecutive dictations
- New misheard forms of words already in `dictionary.json` (propose merging into the existing spelling entry's `heard` list)

Filter for precision:
- Include terms backed by recurrence, unmistakable phonetic garbles, or workspace-verified domain vocabulary.
- Exclude one-off typos, common English words that would cause false-positive replacements in normal speech, and sensitive or private strings (passwords, tokens, API keys, emails, secrets).
- Use `caseSensitive: true` only when case-insensitive matching would collide with a common word (e.g., an acronym like `CAT` or `GO`); otherwise use `caseSensitive: false`.

### 5. Propose changes and wait for approval

Present a concise table covering every proposed change:

| Action | Heard | Replacement | Case-sensitive? | Evidence from log |
| --- | --- | --- | --- | --- |
| New | `corva nib, core vanib` | `Corvanib` | No | 4× in raw log (`"open corva nib"`, ...) |
| Add variation | `fluid audio` | `FluidAudio` | No | 2× in raw log; merges into existing entry |

If no worthwhile candidates appear, report that clearly and stop without modifying `dictionary.json`.

Always ask the user for approval before writing `dictionary.json`, inviting them to accept all, cherry-pick specific rows, or edit any `heard`, `replacement`, or case-sensitivity value.

### 6. Apply approved changes atomically

Once approved:

1. Re-read `dictionary.json` right before writing so any edits made in Corvanib during review are preserved.
2. Apply each approved row:
   - **Existing spelling match**: if a spelling entry (`kind` absent or `"spelling"`) matches `replacement` case-insensitively, append only new trimmed variations to its comma-separated `heard` list (deduplicating case-insensitively), update `replacement` or `caseSensitive` if the user changed them, and set `"enabled": true`.
   - **New spelling entry**: append an object with a fresh uppercase UUID `id` (e.g. `str(uuid.uuid4()).upper()`), `"heard"`, `"replacement"`, `"caseSensitive"`, `"enabled": true`, and omit `"kind"`.
3. Preserve all `"kind": "snippet"` entries and all untouched entries verbatim.
4. Serialize as pretty-printed JSON with sorted keys (matching Corvanib's encoder).
5. Write **atomically** in the same directory:
   - Write to a temporary file next to `dictionary.json` (e.g., `dictionary.json.tmp.<pid>`).
   - Validate that the temp file parses back cleanly as a JSON array of objects.
   - Atomically replace `dictionary.json` with `mv` (or `os.replace`). Remove the temp file if validation fails.

### 7. Confirm live reload

Summarize the added and merged entries. Remind the user that Corvanib reloads `dictionary.json` automatically with no restart needed, and that they can clear old log entries anytime in **Corvanib Settings → Dictionary**.
