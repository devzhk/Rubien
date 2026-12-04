# rubien-cli — Command-Line Reference

`rubien-cli` is the companion CLI for the Rubien reference manager. It operates on the same GRDB database as the app, so changes made via CLI are immediately visible in the GUI and vice versa.

All commands output JSON to stdout (pretty-printed, sorted keys, ISO 8601 dates). Errors go to stderr as `{"error": "..."}`.

```
rubien-cli <subcommand> [options]
```

## Database location

| CLI binary | Resolved `library.sqlite` |
|---|---|
| Mac, embedded helper (`/Applications/Rubien.app/Contents/Helpers/rubien-cli`) | `~/Library/Group Containers/9TXK4V3SS8.group.com.rubien.shared/Rubien/library.sqlite` |
| Mac, SPM build | `~/Library/Application Support/Rubien/library.sqlite` |
| Linux | `$XDG_DATA_HOME/rubien/library.sqlite` (default: `~/.local/share/rubien/`) |

The signed app and its embedded helper share the App Group path; SPM dev builds use a separate path so experiments don't touch the real library. The first run between those modes performs a one-shot migration — see CLAUDE.md "Data layer" for the mechanics. Override anywhere with `RUBIEN_LIBRARY_ROOT=/path/to/dir`.

Library startup errors return a nonzero exit code and a JSON `error` on stderr.
The app offers Retry or Quit. A failed move preserves the original library and
prevents an empty replacement from opening. Close processes using that library
before retrying.

After a successful move, `.rubien-promoted-to` fences the old root against stale
writes. The error names the destination. Point `RUBIEN_LIBRARY_ROOT` at that
verified destination to use the moved library, or at a fresh directory for an
isolated development library. Keep the marker in place; removing it can create
two independent libraries. `--help` and `version` remain available when the
library cannot open.


## Installing on `$PATH`

**Mac (signed app installed):** symlink the bundled helper. Updates pick up the new binary automatically.

```sh
sudo ln -sf /Applications/Rubien.app/Contents/Helpers/rubien-cli /usr/local/bin/rubien-cli
```

**Linux (or Mac SPM build):** install a release build.

```sh
swift build --product rubien-cli -c release
sudo install -m 755 .build/release/rubien-cli /usr/local/bin/rubien-cli
```

Linux needs system deps first — see [Linux CLI](../README.md#linux-cli). For dev iteration, `.build/debug/rubien-cli` (or `swift run rubien-cli`) is the canonical path on both platforms.

---

## Subcommands

| Command | Description |
|---------|-------------|
| `search` | Full-text search across the library |
| `list` | List references with filtering and sorting |
| `get` | Fetch a single reference by ID |
| `add` | Add a reference from any locator (`--source`), inline BibTeX, or a manual title |
| `update` | Update fields on an existing reference |
| `delete` | Delete references by ID |
| `cite` | Generate formatted citations |
| `export` | Export references as JSON, BibTeX, or RIS |
| `properties` | List or manage property definitions, options, and per-reference values (covers tags via the built-in `Tags` property) |
| `read text` | Read a reference's body text — its attached PDF or clipped web page — routed by what it has |
| `read annotations` | List a reference's annotations, PDF and web merged (each item source-tagged) |
| `grep` | Find where a reference's body text says something — PDF pages or web offsets — without retrieving the body (the lookup half of `read`) |
| `stats` | Report tracked reading and Rubien Assistant activity; `--year` selects only the daily calendar slice |
| `stats-clear` | Clear Reading or Assistant statistics behind an explicit `--yes` confirmation and synced reset boundary |
| `jobs` | Manage local scheduled Assistant jobs and inspect their run history |
| `assistant-conversations` | Search, inspect, and delete Rubien-owned local Assistant transcripts (never provider-owned History) |
| `styles` | List available citation styles |
| `version` | Print the CLI marketing version and monotonic build number as JSON (`{"build":8,"version":"0.1.7"}`); the MCP server's version guard requires `build >= MIN_CLI_BUILD` |
| `self-update` | (Linux) Download the latest signed release and replace `rubien-cli` in place after verifying an ed25519 signature; `--check` reports `{current, latest, updateAvailable}` as JSON and changes nothing. On macOS it is a no-op (Rubien.app/Sparkle manages the bundled CLI). |
| `views` | Manage database views |
| `pdf info` | Probe PDF: page count, text-layer flag, and outline-derived sections |
| `pdf page-image` | Render a PDF page as a base64-encoded JPEG/PNG |
| `pdf status` | Show PDF cache + upload-queue state for a reference (JSON only) |
| `pdf download` | Fetch the open-access PDF for a reference and attach it (skip-if-attached; `--force` to replace) |
| `attachment` | List, add, verify, read, export, rename, and remove local PDF/Markdown supplements. Mac and Linux. |
| `mcp` | Run a Model Context Protocol server over stdio, exposing the full 35-tool library catalog by default or its 18 read-only tools with `--read-only` (the in-app Assistant channel; a Node-free replacement for `rubien-mcp-server`). Mac **and** Linux. |
| `sync status` | Inspect iCloud sync state (JSON only). **Mac-only** — Linux builds omit this subcommand entirely. |
| `sync acknowledge-writer-upgrade` | Release v12-readable held changes after every writable Mac is upgraded or offline. **Mac-only** and requires exact confirmation text. |

---

## search

Full-text search across the library. By default queries all 12 indexed FTS columns: `title`, `authorsNormalized` (alias `authors`), `journal`, `abstract`, `notes`, `webContent`, `siteName`, `doi`, `publisher`, `isbn`, `issn`, `institution`. Use `--in` to constrain (e.g. topic searches that should ignore notes/web content) and `--op or` to find references mentioning any of several terms.

```bash
rubien-cli search "neural network" --limit 10
rubien-cli search "transformer attention" --in title,abstract
rubien-cli search "training budget" --scope notes
rubien-cli search "diffusion gan" --op or --in title --limit 50
```

| Argument / Option | Type | Default | Description |
|---|---|---|---|
| `query` | String (required) | — | Search query (space-separated tokens) |
| `-l, --limit` | Int | 20 | Maximum results |
| `--in` | Comma list | (all 12 FTS columns) | Constrain to columns: `title`, `abstract`, `notes`, `authors`, `journal`, `doi`, `publisher`, `isbn`, `issn`, `institution`, `webContent`, `siteName` |
| `--scope` | `everything` \| `papers` \| `notes` | (legacy FTS) | Everything adds PDF/web annotations; papers searches metadata and abstracts across all reference types; notes searches reference notes and PDF/web highlights or annotation notes. Mutually exclusive with `--in`. |
| `--op` | `and` \| `or` | `and` | Combinator across query tokens — `and` = every token must match; `or` = any token |

**Output:** JSON array of reference objects, ranked by full-text relevance (bm25, best match first). (`list --keyword` stays newest-first; use `search` when you want relevance ranking.)

---

Scoped searches return the same reference JSON array, with each reference appearing once even if several annotations match. Metadata and reference notes use FTS prefix matching; annotation text uses Unicode case- and diacritic-insensitive literal substring matching. Multiple terms may match across a reference and its annotations. Existing calls without `--scope` retain their FTS-only behavior. No PDF body text is indexed by this feature.

## list

List references with comprehensive filtering and sorting.

```bash
rubien-cli list --author Smith --year-from 2020 --has-pdf
rubien-cli list --reading-status unread --sort-by year --asc
rubien-cli list --tag 3
rubien-cli list --view 4 --limit 20     # rows from a saved view's query
```

| Option | Type | Default | Description |
|---|---|---|---|
| `-l, --limit` | Int | 0 (all) | Maximum results |
| `--offset` | Int | 0 | Skip first N results (pagination) |
| `--tag` | Int64 | — | Filter by tag ID |
| `--author` | String | — | Filter by author name (fuzzy) |
| `--year-from` | Int | — | Year lower bound |
| `--year-to` | Int | — | Year upper bound |
| `--journal` | String | — | Filter by journal (fuzzy) |
| `--type` | String | — | Filter by reference type (e.g. `"Journal Article"`) |
| `--has-pdf` | Flag | false | Only references with a PDF |
| `--keyword` | String | — | Keyword search across title, abstract, notes |
| `--reading-status` | String | — | Filter by reading status — validated live against the user-extensible Status options (defaults: `unread`, `reading`, `skimmed`, `read`) |
| `--sort-by` | String | — | Sort field: `year`, `dateAdded`, `title` |
| `--asc` | Flag | false | Sort ascending (default descending) |
| `--view` | Int64 | — | List rows matching a **saved view**'s query (by view id, from `views`). Routes through the same query engine as an inline `list`, identical output shape. **Mutually exclusive** with the inline filter/sort options above (errors if combined); `--limit` and `--offset` still apply. |

**Output:** JSON array of reference objects.

---

## get

Fetch a single reference by ID.

```bash
rubien-cli get 42
```

| Argument | Type | Description |
|---|---|---|
| `id` | Int64 (required) | Reference ID |

**Output:** JSON reference object.

---

## add

Add a reference from any locator (identifier, URL, file, folder), an inline BibTeX string, or a manual title.

```bash
# One door: --source routes any locator automatically (spec §5)
rubien-cli add --source "10.1038/s41586-021-03819-2"
rubien-cli add --source "2106.04561"
rubien-cli add --source "PMC4587766"
rubien-cli add --source "https://openreview.net/forum?id=YicbFdNTTy"
rubien-cli add --source "https://aclanthology.org/2025.acl-long.1141.pdf"
rubien-cli add --source "10.1038/s41586-021-03819-2" --no-download-pdf  # opt out
rubien-cli add --source ./references.bib
rubien-cli add --source ./zotero-export                 # folder → Zotero / Markdown
rubien-cli add --source - --format ris < refs.ris       # stdin (CLI only)
# Inline content a locator can't express:
rubien-cli add --bibtex '@article{..., title={...}, ...}'
rubien-cli add --title "My Paper"
```

| Option | Type | Description |
|---|---|---|
| `--source` | String | **One door in** — any locator, routed automatically (§5): identifier (DOI / arXiv / PMID / PMCID / ISBN), paper URL, PDF/Markdown file URL, local file path, folder path, or `-` (stdin). See [Supported Paper URLs](Supported-Paper-URLs.md) for recognized URL patterns; PMCID values (`PMC1234567`) and PMC URLs resolve through NCBI's ID converter, then PubMed/CrossRef; supported PDF URLs are rewritten to landing pages before lookup. |
| `--bibtex` | String | Inline BibTeX source string (can contain multiple entries; persisted per entry, continuing past entry failures) |
| `--title` | String | Title for manual entry (creates a minimal reference) |
| `--format` | String | With `--source`: format hint (`bib`, `ris`, `md`) for a file or stdin source; disambiguates a folder holding both `.bib` and `.md`. |
| `--property` | String | With `--source` folder: property to stamp on every imported reference (default: `Tags`). |
| `--value` | String | With `--source` folder: value to stamp on `--property` (default: folder basename). |
| `--download-pdf` / `--no-download-pdf` | Flag (tri-state) | Fetch (or explicitly skip) the open-access PDF after resolving an identifier / paper URL. Resolver routes download by default when neither flag is given; use `--no-download-pdf` to opt out. Only valid with `--source` on a resolver route (identifier / paper-URL); rejected on file/folder/download-import routes and on `--bibtex`/`--title`. arXiv inputs use the preprint PDF; DOI/PMID/PMCID use OpenAlex's best open-access location; paper URLs use `citation_pdf_url` (eLife uses its API; Nature pages without it, such as news and Research Highlights, use `/articles/<id>.pdf`, which is usually subscriber-only). The reference is saved even if the download fails. |

Exactly one of `--source`, `--bibtex`, or `--title` is required.

> **Removed (v0.4.0 cutover):** `add --identifier <x>` → `add --source <x>` (same resolver, same routing).
>
> | Removed form | Replacement |
> |---|---|
> | `add --identifier "10.1038/x"` | `add --source "10.1038/x"` |
> | `add --identifier "2106.04561" --download-pdf` | `add --source "2106.04561" --download-pdf` |
>
> `--bibtex` / `--title` are kept but now emit the same unified envelope as `--source` (below) instead of the old flat `{reference, status, pdfDownload}` shape.

### Output (unified envelope, spec §5.4)

One shape for every route — `--source`, `--bibtex`, and `--title`:

```jsonc
{
  "items": [
    { "reference": ReferenceDTO,        // absent for queued-unlinked / failed items
      "status": "created" | "existing" | "queued" | "failed",
      "intakeId": 7,                     // queued only
      "input": "…",                     // provenance (locator / file path / bibtex[<n>])
      "pdfDownload": PDFDownloadStatusDTO, // present when a PDF fetch was attempted
      "error": "…" }                    // failed only
  ],
  "summary": { "created": 1, "existing": 0, "queued": 0, "failed": 0 },
  "diagnostics": { "file": "…", "property": "…", "value": "…",
                   "attached": 3, "duplicatesSkipped": 1, "missingPDFs": [ "…" ] }
}
```

- One item per parsed input (multi-entry BibTeX and folders emit several); an intra-batch duplicate emits two items pointing at one reference (the later `existing`). `status: "existing"` means the input matched an existing reference (deduped by normalized DOI / PMID / PMCID / ISBN / URL / ISSN+title+year) and any non-empty incoming fields were folded into the existing row; `reference.id` is the existing row's id.
- `input` provenance: the locator / file path for `--source` routes, `bibtex[<n>]` for inline BibTeX entries (`bibtex` for the zero-entries failure), the title string for `--title`.
- `diagnostics` is present only when the route produces it (`file` for single-file/URL routes; `property`/`value` for folder stamping; `attached`/`duplicatesSkipped`/`missingPDFs` for Zotero). Inline routes never carry it.
- `pdfDownload` is present only when a PDF fetch was attempted: `{ "ok": Bool, "action": String?, "filename": String?, "error": String? }`. `action` values: `"downloaded"`, `"replaced"`, `"already-attached"`, `"already-pending"` (cache row exists but the file hasn't been materialized yet — sync will deliver it), `"skipped"` (no DOI/arXiv identifier AND no scraped `citation_pdf_url`). The item's `status` and the exit code are unaffected by `pdfDownload.ok` — the reference is saved either way.
- Exit code is nonzero **iff zero items succeeded** (succeeded = created/existing/queued). A partial failure exits 0 with the failures visible in `items`. On the all-failed path the full envelope is written to **stderr**; partial/full success goes to stdout.
- A paper URL for an unsigned item (neither the publisher page nor CrossRef lists authors, e.g. a Nature Research Highlight) is saved as `created` with an empty author list, the same as its bare DOI, rather than reported as `failed`. The JSON shape is unchanged.
- Routing highlights: an existing local **path wins** over an identifier-shaped string (escape a DOI with `https://doi.org/…`, a filename with `./name`); every resolver route attempts an open-access PDF download by default; registered-host PDF URLs resolve metadata before attachment, while unregistered `.pdf`/`.md` URLs (e.g. `arxiv.org/pdf/…`) are downloaded and imported directly; remote `.bib`/`.ris` URLs are not supported (download first).

---

## update

Update fields on an existing reference.

```bash
rubien-cli update 42 --title "New Title" --year 2024
rubien-cli update 42 --reading-status read
rubien-cli update 42 --clear-field doi --clear-field abstract
# Edit property cells (built-in and custom) alongside field flags, atomically:
rubien-cli update 42 --properties '{"Status":"Reading","Tags":{"add":["12"]},"7":["ml","nlp"]}'
```

| Argument / Option | Type | Description |
|---|---|---|
| `id` | Int64 (required) | Reference ID |
| `--title` | String | Title |
| `--year` | Int | Publication year |
| `--authors` | String | Authors (`"Last, First; Last, First"`) |
| `--type` | String | Reference type (e.g. `"Book"`) |
| `--journal` | String | Journal name |
| `--volume` | String | Volume |
| `--issue` | String | Issue |
| `--pages` | String | Pages (e.g. `"100-110"`) |
| `--doi` | String | DOI |
| `--url` | String | URL |
| `--abstract` | String | Abstract |
| `--notes` | String | Notes |
| `--publisher` | String | Publisher |
| `--isbn` | String | ISBN |
| `--issn` | String | ISSN |
| `--language` | String | Language |
| `--edition` | String | Edition |
| `--reading-status` | String | `unread`, `reading`, `skimmed`, `read` |
| `--clear-field` | String (repeatable) | Clear a field (e.g. `--clear-field doi --clear-field abstract`) |
| `--properties` | JSON object | Cell payload: property selectors → values, applied atomically with the field flags |

Valid `--clear-field` values: `year`, `journal`, `volume`, `issue`, `pages`, `doi`, `url`, `abstract`, `notes`, `publisher`, `isbn`, `issn`, `language`, `edition`.

### `--properties` cell payload

`--properties` takes a JSON object mapping **property selectors** to values, applied in the same transaction as any field flags above (all-or-nothing).

- **Selector:** an all-digit key is a property **id**; anything else is an exact, case-sensitive property **name**. A digit-only key that overflows `Int64` is an error (never falls back to a name). Two keys resolving to the same property, or any unresolved key, rejects the whole call.
- **Values:**
  - scalar (`"Reading"`, `2024`, `true`) — replace the cell;
  - array (`["ml","nlp"]`) — replace a multiSelect cell with the full set;
  - `{"add":["12"],"remove":["3"]}` — idempotent multiSelect / Tags membership edit (`add` applies before `remove`);
  - `null` — clear a nullable cell.
- **Built-ins** route to their Reference column (Type/Status validated; Year integer; Editors/Translators accept the `--authors` grammar; Accessed Date `YYYY-MM-DD`). `Tags` values are stringified tag ids. `Last Read` / `Read Count` are read-only (rejected). `Type`/`Status` are non-nullable (payload `null` rejected).
- **Custom** properties validate by type (integer-only `number`, `YYYY-MM-DD` `date`, JSON boolean `checkbox`, existing-option `singleSelect`/`multiSelect`, absolute http/https `url`).
- An empty string is an error (use `null` to clear).

Structured errors (`unresolved-selectors` with `ids`/`names`, conflicts, read-only/non-nullable, validation) print to **stderr**; success JSON stays on stdout.

**Output:** JSON updated reference object.

---

## delete

Delete references by ID.

```bash
rubien-cli delete 42 43 44
rubien-cli delete 42 --force
```

| Argument / Option | Type | Default | Description |
|---|---|---|---|
| `ids` | Int64 array | — | Reference IDs to delete |
| `-f, --force` | Flag | false | Skip confirmation prompt |

**Output:** JSON `{"deleted": "id1,id2,..."}`.

---

## cite

Generate formatted citations.

```bash
rubien-cli cite 42 --style apa
rubien-cli cite 42 43 --style ieee --format bibliography
```

| Argument / Option | Type | Default | Description |
|---|---|---|---|
| `ids` | Int64 array (required) | Reference IDs |
| `-s, --style` | String | `apa` | Style: `apa`, `mla`, `chicago`, `ieee`, `harvard`, `vancouver`, `nature` |
| `--format` | String | `text` | Output format: `text`, `bibliography`, `docx-cc` |

**Output formats:**

- **`text`:** `{"style": "...", "inline": "...", "bibliography": ["..."]}`
- **`bibliography`:** `{"style": "...", "entries": ["..."]}`
- **`docx-cc`:** `{"tag": "...", "text": "...", "style": "...", "isShortTag": bool, "fallbackPayload": "..."}`

---

## import (removed)

The `import` subcommand was removed in the v0.4.0 cutover — folded into **`add --source`**, which routes any locator (identifier, URL, file, folder, BibTeX, or title) automatically. See [`add`](#add).

| Old | New |
|---|---|
| `import refs.bib` | `add --source refs.bib` |
| `import ./zotero-export` | `add --source ./zotero-export` |
| `import - --format md` | `add --source - --format md` |
| `import ./paper.pdf` | `add --source ./paper.pdf` |

`add --source` returns the unified `{items, summary, diagnostics}` envelope (spec §5.4) rather than `import`'s per-file shape.

## export

Export references as JSON, BibTeX, or RIS.

```bash
rubien-cli export --format bibtex
rubien-cli export 42 57 --format bibtex
rubien-cli export --view 7 --format ris
rubien-cli export 42 57 --format bibtex --output papers.bib
```

| Argument / option | Type | Default | Description |
|---|---|---|---|
| `ids` | Int64 array | none | Reference IDs in output order; duplicates keep their first occurrence |
| `-f, --format` | Enum | `json` | `json`, `bibtex`, `ris`; unknown values fail |
| `--view` | Int64 | none | Export all rows matching a saved view; mutually exclusive with `ids` |
| `-o, --output` | Path | none | Atomically write a file and print a JSON receipt instead of raw bytes |
| `--force` | Flag | false | Replace an existing `--output` file; invalid without `--output` |

**Output:** JSON array (default), or plain-text BibTeX/RIS to stdout.
With `--output`, stdout is `{format,path,referenceCount}`. Missing explicit IDs
fail as a complete selection with an `unresolved-reference-ids` envelope; a
missing saved view fails with `view-not-found`. The parent directory must exist,
and an existing file is never replaced without `--force`.

---

## properties

Manage **property definitions** and their **options**, and list **per-reference values**. Per-reference value *writes* moved to the unified cell payload — `rubien-cli update <ref> --properties '{...}'` (see [update](#update)). The seeded built-in `Tags` PropertyDefinition (`defaultFieldKey: "tags"`) routes through the `Tag` + `ReferenceTag` tables transparently, so tag definition/option operations live here too — there is no separate `tags` subcommand.

> **Migrating from the removed legacy mutation flags** (removed in 0.4.0)
>
> | Removed form | Replacement |
> |---|---|
> | `properties --rename --id 42 --name Y` | `properties --update --id 42 --name Y` |
> | `properties --show --id 42` | `properties --update --id 42 --set-visible true` |
> | `properties --hide --id 42` | `properties --update --id 42 --set-visible false` |
> | `properties --rename-option --id 42 --from A --to B` | `properties --update-option --id 42 --option A --to B` |
> | `properties --set --reference 7 --id 42 --value V` | `update 7 --properties '{"42": "V"}'` (key = property id or name) |
> | `properties --set --reference 7 --id 43 --value "a,b"` | `update 7 --properties '{"43": ["a","b"]}'` (multiSelect replace) |
> | `properties --set --add-value --reference 7 --id 43 --value "a"` | `update 7 --properties '{"43": {"add": ["a"]}}'` |
> | `properties --set --remove-value --reference 7 --id 43 --value "a"` | `update 7 --properties '{"43": {"remove": ["a"]}}'` |
> | `properties --clear --reference 7 --id 42` | `update 7 --properties '{"42": null}'` |

> **Migrating from `rubien-cli tags`** (retired)
>
> | Old `tags` command | New equivalent |
> |---|---|
> | `tags` | `properties --name Tags` |
> | `tags --reference 42` | `properties --reference 42` (Tags appears in the listed values) |
> | `tags --create --name X --color #abc` | `properties --add-option --id <Tags id> --value X --color #abc` (returns the new tag's id as `value`) |
> | `tags --rename --id 5 --name Y` | `properties --update-option --id <Tags id> --option 5 --to Y` |
> | `tags --delete 5` | `properties --delete-option --id <Tags id> --value 5 [--replace-with <other tag id>]` |
> | `tags --assign --reference 42 --tags 1,3,5` | `update 42 --properties '{"Tags": {"add": ["1","3","5"]}}'` |
> | `tags --remove-tags --reference 42 --tags 3` | `update 42 --properties '{"Tags": {"remove": ["3"]}}'` |
>
> Resolve `<Tags id>` once with `properties --name Tags` (or look it up by `defaultFieldKey == "tags"`).

```bash
rubien-cli properties                                              # List all definitions
rubien-cli properties --visible                                    # Only visible definitions
rubien-cli properties --id 3 --id 7                                # Subset by id (repeatable)
rubien-cli properties --name Tags --name modality                  # Subset by name (repeatable, exact)
rubien-cli properties --create --name "Status" \
  --type singleSelect --options "todo,doing,done"
rubien-cli properties --create --name "Themes" \
  --type multiSelect --options "ml,nlp,vision"
rubien-cli properties --update --id 42 --name "Stage"                        # Rename
rubien-cli properties --update --id 42 --set-visible false                   # Hide (true to show)
rubien-cli properties --update --id 42 --name "Stage" --set-visible false    # Rename + hide in one transaction

# Options
rubien-cli properties --add-option --id 42 --value "blocked"       # Append option (creates a Tag for the Tags property)
rubien-cli properties --update-option --id 42 --option "blocked" --to "stalled" --color "#FF0000"   # rename and/or recolor in one transaction
rubien-cli properties --delete-option --id 42 --value "stalled" --replace-with "doing"
rubien-cli properties --delete-option --id 42 --value "stalled" --clear-in-use   # clear it from affected references instead of migrating

# Definition lifecycle
rubien-cli properties --delete 42                                  # Deletes a custom definition; built-ins are refused

# Per-reference values (reads live here; writes moved to `update --properties`)
rubien-cli properties --reference 7                                # List values set on reference 7
rubien-cli update 7 --properties '{"Stage": "doing", "43": {"add": ["rl"]}}'   # Write cells (see the update section)
```

| Option | Type | Default | Description |
|---|---|---|---|
| `--visible` | Flag | false | Restrict the default list to visible definitions. Ignored when `--id` / `--name` is supplied — explicit selectors always win. |
| `--id` | Int64 (repeatable) | — | With operations: single property target. With list: repeatable filter selector. Errors with `unresolved-selectors` when any id doesn't exist. |
| `--name` | String (repeatable) | — | With `--create` / `--update`: target name (single value). With list: repeatable filter selector (exact, case-sensitive). Errors with `unresolved-selectors` when any name doesn't match. |
| `--create` | Flag | false | Create a new definition (requires `--name` and `--type`) |
| `--type` | String | — | Property type (with `--create`): `string`, `url`, `number`, `singleSelect`, `multiSelect`, `date`, `checkbox` |
| `--options` | String | — | Comma-separated option values for `singleSelect`/`multiSelect` (with `--create`); colors auto-assigned |
| `--delete` | Int64 | — | Delete a definition by ID; built-in (`isDefault: true`) definitions are refused |
| `--update` | Flag | false | Definition update: rename and/or change visibility in one transaction (requires `--id` and at least one of `--name` / `--set-visible`). Built-in rename is refused; all-digit names rejected. |
| `--set-visible` | Bool | — | Visibility to set with `--update` (`true` or `false`). Distinct from the `--visible` list filter. |
| `--add-option` | Flag | false | Append a select option (requires `--id` and `--value`). For the Tags property, creates a new Tag; the response's option `value` is the new tag's id. |
| `--update-option` | Flag | false | Option update: rename and/or recolor in one transaction (requires `--id` and `--option`, at least one of `--to` / `--color`). Renames bulk-update affected references. Addresses the option by its original identity (for Tags, the stringified tag id). Type's options stay immutable (recolor included). |
| `--option` | String | — | Existing option value to update (with `--update-option`). For Tags, the stringified tag id. |
| `--delete-option` | Flag | false | Remove a select option (requires `--id`, `--value`). Errors `optionInUse` for in-use options unless `--replace-with` or `--clear-in-use` is supplied. For Tags, `--value` is the stringified tag id; `--replace-with` re-tags affected references before removing the old tag. |
| `--value` | String | — | Option value (with `--add-option` / `--delete-option`). For Tags, `--delete-option` takes the stringified tag id. |
| `--color` | String | auto | Hex color (`#RRGGBB`). With `--add-option`: unused palette color auto-assigned if omitted. Also the recolor value with `--update-option`. |
| `--to` | String | — | New option value (with `--update-option`). For Tags, the new display name. |
| `--replace-with` | String | — | Replacement option for in-use values when deleting (with `--delete-option`). For Tags, the stringified id of another tag. |
| `--clear-in-use` | Flag | false | When deleting an in-use option (with `--delete-option`), clear it from affected references instead of refusing (singleSelect loses its value; multiSelect drops just this option). Mutually exclusive with `--replace-with`. |
| `--reference` | Int64 | — | Reference ID — list that reference's property values. Writes go through `update <ref> --properties`. |

**Output shapes:**

Listing (default): JSON array of `PropertyDefinition` objects. For the Tags property, `options` is one entry per Tag row:

```json
[
  {
    "id": 3,
    "name": "Tags",
    "type": "multiSelect",
    "options": [
      {"value": "1", "label": "Important", "color": "#FF0000"},
      {"value": "2", "label": "Read-Later", "color": "#34C759"}
    ],
    "sortOrder": 2,
    "isDefault": true,
    "defaultFieldKey": "tags",
    "isVisible": true
  },
  {
    "id": 7,
    "name": "modality",
    "type": "multiSelect",
    "options": [
      {"value": "ml",     "label": "ml",     "color": "#007AFF"},
      {"value": "nlp",    "label": "nlp",    "color": "#34C759"},
      {"value": "vision", "label": "vision", "color": "#FF9500"}
    ],
    "sortOrder": 12,
    "isDefault": false,
    "defaultFieldKey": null,
    "isVisible": true
  }
]
```

For non-Tags select properties, `value` and `label` are equal — they're both the option string. Always render `label`; address mutations by `value`. The Tags property uses the **stable tag id as `value`** so renames don't break stored references.

Listing with `--reference <id>`: JSON array of values on that reference (Tags appears here too when the reference has any tags, with `value` being the JSON-encoded array of stringified tag ids):

```json
[
  { "propertyId": 1, "name": "Status", "type": "singleSelect", "value": "doing" },
  { "propertyId": 3, "name": "Tags",   "type": "multiSelect",  "value": "[\"1\",\"2\"]" }
]
```

multiSelect values stored through `update --properties` echo back here as the JSON-encoded string array the engine stored (e.g. `"[\"ml\",\"nlp\"]"`), matching what the app decodes.

`--create` / `--update` / `--add-option` / `--update-option` / `--delete-option`: single `PropertyDefinition` object (same shape as listing entries). `--delete` returns a short confirmation dict.

**Selector behavior:**
- `--id` / `--name` are repeatable on the list operation. Operations that take a single target (`--update`, `--update-option`, etc.) error if more than one is supplied.
- Explicit selectors override `--visible` filtering — passing `--id <hidden>` returns the property regardless.
- Any unresolved id or name aborts with a non-zero exit and `{"error": "unresolved-selectors", "ids": [...], "names": [...]}` on **stderr** (stdout stays reserved for success JSON).

**Guards:**
- `--delete` on a built-in definition (Tags, Type, Year, etc.) returns an error and leaves the row untouched.

---

## read

Read a reference's body text or annotations without knowing whether it is a
PDF or a clipped web page. `read` routes by what the reference has:

```
rubien-cli read text <id> [--pages <range>] [--section <title>]...
                          [--start <offset>] [--max-chars <n>] [--source pdf|web]
                          [--format markdown|html]
rubien-cli read annotations <id> [--source pdf|web]
```

Source selection for `read text`, in order: an explicit `--source` wins;
otherwise `--pages`/`--section` imply `pdf` and `--start`/`--format` imply `web`;
otherwise PDF wins when the reference has both. Every response reports
`source` (what was read) and `available` (what could be read now, ordered
`["pdf","web"]`). A PDF that is attached in the library but not materialized
on this device is not readable — the error says so (see `pdf status`).

### read text

PDF-source response (page-keyed; `--pages`/`--section` select, mutually
exclusive; `--max-chars` truncates at page boundaries, always returning at
least one page):

```json
{ "id": 42, "source": "pdf", "available": ["pdf", "web"],
  "pageCount": 12, "selection": { "mode": "page", "pages": "1-3" },
  "pages": [ { "index": 1, "text": "…", "sectionPath": ["1 Introduction"] } ],
  "truncated": false, "hasTextLayer": true }
```

Web-source response (one flat body window; `--start`/`--max-chars` paginate,
character-boundary truncation; `start` past end returns `content: ""`):

```json
{ "id": 7, "source": "web", "available": ["web"],
  "url": "https://…", "siteName": "…",
  "contentFormat": "markdown", "sourceFormat": "html",
  "content": "…", "contentLength": 84213, "start": 0,
  "returnedChars": 50000, "truncated": true, "annotationCount": 3 }
```

Web content is returned as compact Markdown by default. HTML-backed clips are
projected and cached locally; imported Markdown passes through unchanged.
`--format html` explicitly returns the extracted HTML fragment when HTML is the
canonical source. It does not return the original page DOM. `contentFormat`
describes the returned representation; `sourceFormat` describes the canonical
stored representation.

When `--section` is used, `selection` echoes `mode: "section"` plus
`requested` (the substrings you passed), `matchedSections`, and `unmatched`
so you can tell which titles resolved.

Errors: unknown reference; neither source readable (message names the PDF
state: not attached / not materialized on this device / file missing on
disk); a requested or param-implied source that is unavailable; mixed
addressing (`--pages`/`--section` with `--start`/`--format`); requesting HTML
for a Markdown-only import; `--section` on a PDF without an outline
(`no-outline` — fall back to `--pages`).

### read annotations

One JSON array, PDF and web-clip annotations merged; each item carries
`source: "pdf" | "web"`. PDF items add `pageIndex` and `selectedText`; web
items add the W3C TextQuoteSelector triple (`anchorText`, `prefixText`,
`suffixText`) that locates the highlight inside the `read text` web body.
All items carry `id`, `type`, `color`, `noteText`, `dateCreated`, `dateModified`.
Ordered PDF-first by page, then web by creation date. Missing reference or
no annotations → `[]` (exit 0, not an error). `--source pdf|web` filters.

---

## grep

Find **where** a reference's body text says something — without retrieving the
body. The lookup half of the `read` workflow: grep locates, `read text`
retrieves.

```
rubien-cli grep <id> "<query>" [--regex] [--source pdf|web] [--context-chars N]
    [--pages <range>] [--max-pages N] [--snippets-per-page N]   # PDF-scoped
    [--max-matches N] [--format markdown|html]                  # web-scoped
```

Source selection mirrors `read`: explicit `--source` wins; PDF-scoped flags
imply `pdf` and `--max-matches`/`--format` imply `web`; otherwise PDF wins when the
reference has both. Matching is case-insensitive (`--regex` for regular
expressions; `(?-i:…)` restores case sensitivity). Matches are
non-overlapping, leftmost-first; zero-width regex matches are discarded.

PDF-source response — hits anchor to **pages** (follow up with
`read text --pages`); snippets come from normalized extracted text:

```json
{ "id": 42, "source": "pdf", "available": ["pdf"],
  "query": "theorem", "isRegex": false,
  "pageCount": 12, "hasTextLayer": true,
  "totalMatches": 5, "totalMatchingPages": 2, "truncated": false,
  "pages": [ { "page": 4, "sectionPath": ["3 Main Results"], "matchCount": 2,
               "snippetsTruncated": false, "snippets": ["…"] } ] }
```

`totalMatches`/`totalMatchingPages` are counted before the `--max-pages` cut.
A scanned PDF (no text layer) returns success with `hasTextLayer: false` and
no hits — fall back to `pdf page-image`.

Web-source response — hits anchor to **exact character offsets** into the
chosen representation, in the same coordinates `read text --start` consumes.
Markdown is the default; pass the same `--format html` to both commands when
searching and reading extracted HTML:

```json
{ "id": 7, "source": "web", "available": ["web"],
  "query": "theorem", "isRegex": false,
  "contentFormat": "markdown", "sourceFormat": "html",
  "contentLength": 84213, "totalMatches": 3, "totalEntries": 2, "truncated": false,
  "matches": [ { "start": 18342, "matchCount": 2,
                 "snippet": "… we now state the theorem …" } ] }
```

Nearby matches merge into one entry (`matchCount` counts the cluster;
`start` is the first match's offset). `--max-matches` caps entries;
`totalEntries` counts clusters before the cap.

Errors: unknown reference; neither source readable; a requested or implied
source that is unavailable; PDF-scoped flags mixed with `--max-matches` or
`--format`;
empty query; `invalid-regex`; PDF extraction failures pass through the
`pdf`-family error envelope (`encrypted`, `invalid-page-range: …`).

---

## styles

List available citation styles.

```bash
rubien-cli styles
```

No options.

**Output:** JSON array of `{id, title, isBuiltin, citationKind}`.

---

## version

Print the CLI's marketing version and monotonic build number. The values are
baked into the binary at build time from `VERSION` / `BUILD.txt` (regenerated
into `Sources/RubienCLI/GeneratedVersion.swift` by
`scripts/generate-cli-version.sh`; `release.sh` regenerates and commits it each
release). The MCP server probes this on startup and refuses to run against a CLI
older than its `MIN_CLI_BUILD`, so `build` is the field that gates
compatibility — not the marketing `version`.

```bash
rubien-cli version
```

No options.

**Output:**

```json
{
  "build": 8,
  "version": "0.1.7"
}
```

---

## self-update

Update `rubien-cli` in place from the latest signed GitHub release. **Linux only** — on macOS it prints a no-op notice (Rubien.app updates the bundled CLI via Sparkle).

```
rubien-cli self-update [--check]
```

- `--check` — report the latest available version as JSON and change nothing.

On Linux, `self-update` downloads the latest `rubien-cli-*-linux-x86_64.tar.gz` and its `.sig` from the [Rubien GitHub release](https://github.com/devzhk/Rubien/releases/latest), verifies the ed25519 signature with the public key compiled into the binary, and only then replaces the binary and its `*.resources` bundles (transactionally, with rollback on failure). It refuses to replace the binary with a build that is not strictly newer than the running one.

**Output** (`--check`):
```json
{
  "current" : "0.1.7",
  "latest" : "0.1.8",
  "updateAvailable" : true
}
```

---

## views

Manage database views (saved filter/sort/group configurations). To run a
view's filter → sort → group pipeline and print the matching references, use
**`list --view <id>`** (the `views --query` mode was removed in the v0.4.0
cutover).

```bash
rubien-cli views                                              # List all
rubien-cli views --create --name "Unread Papers"
rubien-cli views --create --name "Recent Reading" \
  --filters '[{"target":{"kind":"builtin","value":"readingStatus"},"op":"isAnyOf","value":{"kind":"selectKeys","value":["reading","read"]}}]' \
  --sorts '[{"target":{"kind":"builtin","value":"dateAdded"},"ascending":false}]' \
  --group-by '{"target":{"kind":"builtin","value":"dateAdded"},"dateBin":"month","collapsed":[],"showEmpty":false}'
rubien-cli list --view 3 --limit 50                           # Run the view's pipeline (was `views --query`)
rubien-cli views --rename 3 --name "Urgent Papers"
rubien-cli views --delete 3
```

| Option | Type | Default | Description |
|---|---|---|---|
| `--create` | Flag | false | Create a new view |
| `--name` | String | — | View name (with `--create` or `--rename`) |
| `--delete` | Int64 | — | Delete view by ID (default view cannot be deleted) |
| `--rename` | Int64 | — | Rename view by ID |
| `--filters` | String | `[]` | JSON `[ViewFilter]` (with `--create`) |
| `--sorts` | String | default sort | JSON `[ViewSort]` (with `--create`) |
| `--group-by` | String | — | JSON `GroupConfig` (with `--create`) |

### FieldTarget

Identifies the column a filter/sort/group targets. Tagged union:

```json
{"kind": "builtin", "value": "year"}
{"kind": "custom",  "value": 42}
```

Built-in `value` is one of: `title`, `authors`, `year`, `journal`,
`referenceType`, `tags`, `readingStatus`, `dateAdded`, `dateModified`,
`lastReadAt`, `readCount`, `doi`, `publisher`, `volume`, `issue`, `pages`,
`pdfAttached`.

Custom `value` is a `propertyDefinition.id` (from `rubien-cli properties`).

### FilterValue

Tagged union; the variant must match the operator's expected payload type:

```json
{"kind": "text",       "value": "transformer"}
{"kind": "number",     "value": 2017}
{"kind": "date",       "value": "2026-01-15T00:00:00Z"}
{"kind": "datePreset", "value": {"preset": "lastNDays", "n": 7}}
{"kind": "selectKeys", "value": ["reading", "read"]}
{"kind": "bool",       "value": true}
{"kind": "none"}
```

Date presets: `today`, `yesterday`, `tomorrow`, `thisWeek`, `thisMonth`,
`thisYear`, `nextWeek`, `nextMonth`, `lastNDays` (requires `n`), `nextNDays`
(requires `n`).

`none` is used for the nullary operators (`isEmpty`, `isNotEmpty`,
`isChecked`, `isUnchecked`).

### Operators by field kind

Each column has a kind (derived from the field type). The valid operators
depend on the kind:

| Kind | Operators |
|---|---|
| text | `equals`, `notEquals`, `contains`, `notContains`, `startsWith`, `endsWith`, `isEmpty`, `isNotEmpty` |
| number | `equals`, `notEquals`, `greaterThan`, `lessThan`, `greaterOrEqual`, `lessOrEqual`, `isEmpty`, `isNotEmpty` |
| date | `equals`, `notEquals`, `greaterThan`, `lessThan`, `greaterOrEqual`, `lessOrEqual`, `isWithin`, `isEmpty`, `isNotEmpty` |
| singleSelect | `equals`, `notEquals`, `isAnyOf`, `isNoneOf`, `isEmpty`, `isNotEmpty` |
| multiSelect | `contains`, `notContains`, `containsAnyOf`, `containsNoneOf`, `containsAllOf`, `isEmpty`, `isNotEmpty` |
| checkbox | `isChecked`, `isUnchecked` |

`isWithin` expects a `datePreset` value. `isAnyOf`/`isNoneOf`/`contains*`
expect `selectKeys`. `contains`/`notContains` on multiSelect read only the
first element of `selectKeys` (the UI funnels them through the same editor).

### ViewFilter JSON format

```json
[
  {
    "target": {"kind": "builtin", "value": "readingStatus"},
    "op": "isAnyOf",
    "value": {"kind": "selectKeys", "value": ["unread", "reading"]}
  },
  {
    "target": {"kind": "builtin", "value": "year"},
    "op": "greaterThan",
    "value": {"kind": "number", "value": 2020}
  }
]
```

Filters AND together — a reference passes iff every filter matches.

### ViewSort JSON format

```json
[
  {"target": {"kind": "builtin", "value": "dateAdded"}, "ascending": false},
  {"target": {"kind": "builtin", "value": "title"},     "ascending": true}
]
```

Multi-column: first sort is primary, later sorts break ties. Nulls always
sort last. Sorts targeting a multiSelect kind are silently dropped.

### GroupConfig JSON format

```json
{
  "target": {"kind": "builtin", "value": "tags"},
  "dateBin": null,
  "customOrder": null,
  "collapsed": [],
  "showEmpty": false
}
```

Fields: `target` (required), `dateBin` (one of `week`, `month`, `year`; only
meaningful for date targets), `customOrder` (optional array of keys
overriding natural order), `collapsed` (UI state), `showEmpty` (seeds empty
buckets for every known option of a finite single-select). Grouping on text
or number kinds is disallowed.

### Output

Listing and create/rename emit a `DatabaseViewDTO`:

```json
{
  "id": 3,
  "name": "Recent Reading",
  "icon": "tablecells",
  "isDefault": false,
  "displayOrder": 1,
  "scope": {"all": {}},
  "columns": [/* [ColumnConfig] */],
  "filters": [/* [ViewFilter] — tagged-union shape above */],
  "sorts":   [/* [ViewSort]   — tagged-union shape above */],
  "groupBy": null,
  "dateCreated": "2026-04-15T10:30:00Z",
  "dateModified": "2026-04-15T10:30:00Z"
}
```

`list --view <id>` emits a reference array (same shape as `list` / `search`).

---

## pdf

Inspect, fetch, and render a reference's attached PDF. The read subcommands
(`info` / `page-image`) operate on the local file resolved via
`AppDatabase.pdfFilename(for:)` (the per-device `pdfCache` row's
`localFilename`, joined to the library's PDF storage directory). Body-text
extraction lives in the kind-agnostic `read text` (PDF page/section selection
is text-layer only, no OCR); `pdf info`'s `hasTextLayer` flag marks scanned /
image-only PDFs (`false`), for which you fall back to `pdf page-image`.
`pdf download` mutates: it fetches the open-access PDF and attaches it to the
reference.

### pdf info

Probe a PDF's structure before fetching content. Returns page count,
text-layer signal (sampled across first/middle/last page), file size,
encryption flag, embedded title, and the flattened outline. The outline's
`endPage` is computed via the "next entry at same-or-shallower level − 1"
rule so a parent section's range correctly spans all its descendants.

```bash
rubien-cli pdf info 42
```

| Argument | Type | Description |
|---|---|---|
| `id` | Int64 (required) | Reference ID |

**Output:**

```json
{
  "id": 42,
  "pageCount": 14,
  "hasTextLayer": true,
  "fileBytes": 1842331,
  "isEncrypted": false,
  "documentTitle": "Attention Is All You Need",
  "sections": [
    { "title": "1 Introduction", "level": 1, "startPage": 1, "endPage": 2 },
    { "title": "2 Background", "level": 1, "startPage": 3, "endPage": 4 },
    { "title": "3 Model Architecture", "level": 1, "startPage": 5, "endPage": 8 },
    { "title": "5 Conclusion", "level": 1, "startPage": 13, "endPage": 14 }
  ]
}
```

`sections` is `null` when the PDF has no outline at all — fall back to
`--pages` ranges in that case.

### pdf page-image

Render a single page as a base64-encoded image — useful for tables,
figures, equations, or pages where text extraction is sparse.

JPEG by default with quality stepdown to honor `--max-bytes`; PNG mode is
opt-in for lossless output but hard-fails on the byte cap.

```bash
rubien-cli pdf page-image 42 --page 7
rubien-cli pdf page-image 42 --page 1 --scale 3.0 --format png
```

| Argument / Option | Type | Default | Description |
|---|---|---|---|
| `id` | Int64 (required) | — | Reference ID |
| `--page` | Int (required) | — | Page number (1-indexed) |
| `--scale` | Double | 2.0 | Render scale (≈ 192 DPI at 2.0). 1.0 ≈ 96 DPI. |
| `--max-bytes` | Int | 2000000 | Hard cap on image bytes; JPEG retries at quality 0.9→0.75→0.6→0.45 |
| `--format` | `jpeg` \| `png` | `jpeg` | Output format |

**Output:**

```json
{
  "id": 42,
  "page": 7,
  "mimeType": "image/jpeg",
  "data": "<base64-encoded image bytes>",
  "widthPx": 1632,
  "heightPx": 2112,
  "qualityUsed": 0.9
}
```

`qualityUsed` is `null` for PNG output. The MCP wrapper decodes `data`
and re-emits as an MCP image content block so claude.ai chat displays
the page directly.

### pdf status

Diagnostic dump of a reference's `pdfCache` row + upload-queue state.
Used to answer "is this PDF cached locally on this device? what's its
hash? is it still pending upload?" without spelunking SQLite. Reads
only — never mutates.

```bash
rubien-cli pdf status 42
```

| Argument | Type | Description |
|---|---|---|
| `id` | Int64 (required) | Reference ID |

**Output (cached locally):**

```json
{
  "referenceId": 42,
  "cached": true,
  "localFilename": "abc-123_paper.pdf",
  "contentHash": "deadbeef...",
  "assetVersion": 1,
  "materializedAt": "2026-04-29T22:00:00Z",
  "lastOpenedAt": "2026-04-29T22:00:00Z",
  "inUploadQueue": false
}
```

**Output (no cache row at all):**

```json
{
  "referenceId": 999,
  "cached": false
}
```

When the reference has no `pdfCache` row, only `referenceId` and
`cached: false` are emitted — the optional fields are omitted entirely
so callers can rely on key presence as a signal. `cached` is `true`
only when `materializedAt` is non-null (the file has actually been
written to local storage on this device); a row whose `materializedAt`
is `null` is a pull-side placeholder waiting to be downloaded.

### pdf download

Fetch the open-access PDF for a reference and attach it. Resolution order:
arXiv direct (if the reference has an arXiv ID), then bioRxiv/medRxiv
direct (when `doi` starts with `10.1101/` AND `journal` is `bioRxiv` or
`medRxiv`), then OpenAlex OA lookup by DOI. Skip-if-attached by default;
`--force` detaches the existing PDF (file + cache row) and re-downloads.
Mirrors the GUI's detail-view "Download PDF" button.

```bash
rubien-cli pdf download 42
rubien-cli pdf download 42 --force
```

| Argument / Option | Type | Description |
|---|---|---|
| `id` | Int64 (required) | Reference ID |
| `--force` | Flag | Replace an existing attached PDF instead of skipping. Detaches and removes the old file before fetching. |

**Output (success):**

```json
{
  "id": 42,
  "ok": true,
  "action": "downloaded",
  "filename": "abc-2106.04561.pdf"
}
```

`action` values:

- `"downloaded"` — first attach for this reference.
- `"replaced"` — `--force` swapped out a prior PDF.
- `"already-attached"` — skip path; the file is on disk locally. `filename` is the existing filename.
- `"already-pending"` — a `pdfCache` row exists but `materializedAt` is `null` (sync will deliver the asset). `filename` is `null`. We do not re-fetch in this state to avoid colliding with the incoming sync delivery.

**Failure modes** (exit non-zero, `{"error": ...}` on stderr):

- Reference not found.
- Reference has no DOI or arXiv identifier (`canDownloadPDF` is false).
- Network failure or non-PDF response from the upstream source.
- DB write failure on attach.
- Verification read failure after attach (rare; library may need reconciliation — run `pdf download <id>` again).

**Cross-process sync kick.** After a successful attach, the CLI posts a
Darwin notification (`PDFUploadQueueBroadcaster`); the running app's
`SyncCoordinator` subscribes and kicks the PDF upload-queue drainer
immediately, so the new attachment uploads to CloudKit without waiting
for the next app launch.

---

## stats

```bash
rubien-cli stats [--year <1970...9999>]
```

Returns the shared activity DTO used by the Home dashboard and
`rubien_reading_activity`. Omitting `--year` selects the current local Gregorian
year. The selected year affects only `yearActivity.dailyActivity`; tracked
totals, the locale-defined current week, streaks, and recent papers cover the
current retained generation since tracking began or the last clear.

A paper-day qualifies after its per-installation components sum to at least 60
estimated foreground-reader seconds. Sub-threshold paper-days are omitted. Once
qualified, all accumulated seconds (including the first 60) contribute. Daily
history and Rubien Assistant session statistics begin with the shipping version
that introduced this feature; legacy open counts are not backfilled.

## stats-clear

```bash
rubien-cli stats-clear --kind reading --yes
rubien-cli stats-clear --kind assistant --yes
```

Clears only the selected activity category and returns `{"cleared":"reading"}`
or `{"cleared":"assistant"}`. The reset boundary syncs when iCloud library sync
is enabled; an offline peer can lose pre-clear activity when it later learns the
boundary. The command returns after the local transaction and posts the normal
cross-process library-change notification without waiting for CloudKit.

## jobs

Manage scheduled Assistant jobs stored locally in `library.sqlite`. Schedules do
not sync through iCloud and execute only while the Rubien app is open on that Mac.
The app catches up the most recent missed occurrence when it next launches or wakes.

```bash
rubien-cli jobs list
rubien-cli jobs get <job-id>
rubien-cli jobs create --name "Morning papers" \
  --prompt "Find relevant papers released in the last 24 hours" \
  --weekdays daily --time 08:00 --provider claude
rubien-cli jobs update <job-id> --weekdays mon,wed,fri --time 07:30
rubien-cli jobs enable <job-id> --enabled false
rubien-cli jobs runs --job-id <job-id> --limit 20
rubien-cli jobs delete-run <run-id>
rubien-cli jobs delete <job-id>
```

`--weekdays` accepts comma-separated weekday names (`mon` through `sun`) or
`daily`, `weekdays`, and `weekends`. `--time` is a local 24-hour wall-clock time
in `HH:mm` form. Providers are `claude`, `codex`, and `antigravity`; any other
value is `Invalid provider '<value>'. Use claude, codex, or antigravity.` The CLI
accepts `antigravity` even while the app keeps that provider hidden; a run
whose provider the app cannot start ends `failed` with `providerUnavailable`.
Antigravity jobs always have web search on (their `webAccess` value is stored
but not applied). An Antigravity run fails closed with `launchFailed` if
Rubien's Antigravity home has MCP servers, plugins, or hooks of its own, and
fails with `providerFailed` (or `permissionDenied` after a denied tool) if the
agent reaches a tool Rubien doesn't allow; the run's transcript names the tool.
Creation also supports
`--model`, `--effort`, `--paused`, `--no-web-access`, and `--no-notify`.
`jobs update` accepts the same definition fields; boolean values use explicit
`true`/`false` options (`--enabled`, `--web-access`, and
`--notify-on-completion`). Pass an empty string to `--model` or `--effort` to
clear that override.

The JSON job shape includes `id`, `name`, `prompt`, `weekdayMask`, `weekdays`,
`localTime`, `enabled`, provider options, `nextRunAt`, `createdAt`, and
`dateModified`. Run rows include their trigger, local occurrence key, lifecycle
timestamps, status, provider session ID, failure kind, unread state,
`assistantTranscriptState`, and optional `assistantTranscriptStatusCode`. The
transcript fields describe local capture/import availability; they never replace
the provider execution `failureKind`.
`jobs delete-run` accepts only a terminal run. It removes the run from Rubien's
visible history and clears Rubien's local provider-session link, but does not
delete the provider-owned conversation. A minimal hidden occurrence marker is
retained so a scheduled occurrence cannot execute a second time.

> **Storage-root warning:** the signed app and bundled CLI helper share the App
> Group library, but `swift run rubien-cli` normally uses
> `~/Library/Application Support/Rubien/`. When managing the installed app's
> schedules from a development CLI, set `RUBIEN_LIBRARY_ROOT` to the app's active
> root explicitly; otherwise you will create jobs in a different library.

## assistant-conversations

Reads and manages the normalized transcripts Rubien has saved locally. These
commands never scan Claude/Codex History, start a provider process, expose
attachment bytes, or delete provider-owned sessions.

```bash
rubien-cli assistant-conversations list --provider codex --limit 20
rubien-cli assistant-conversations list --reference-id 42 --search "encoder free"
rubien-cli assistant-conversations get <conversation-id> --limit 200
rubien-cli assistant-conversations get <conversation-id> --cursor <older-cursor>
rubien-cli assistant-conversations delete <conversation-id>
rubien-cli assistant-conversations clear --before 2026-07-01T00:00:00Z --confirm
rubien-cli assistant-conversations clear --confirm
```

`list` accepts `--provider claude|codex|antigravity` (anything else fails with
`Invalid provider '<value>'. Use claude, codex, or antigravity.`), `--reference-id`, `--attachment-id`, `--search`, and a
positive `--limit` (default 50). It returns conversation metadata, a bounded
preview, and turn count. `--attachment-id` takes an attachment UUID and cannot be
combined with `--reference-id`. Attachment-reader conversations have
`contextKind: "attachment"` and an `attachmentSyncId`; primary-reader conversations
keep `contextKind: "reference"` and `referenceId`. Search uses local FTS over visible user/assistant text
and paper titles; internal reasoning, raw tool traffic, and attachment metadata
are not indexed.

`get` returns the newest page of deterministically ordered normalized entries,
the turns and attachment metadata referenced by that page, and an opaque
`olderCursor` when earlier entries remain. Pass that value back with `--cursor`
to read the next older page of the same conversation; cursors are
conversation-scoped. `--limit` defaults to 200 and accepts 1–500.
Attachment paths are library-relative and may be absent for provider imports;
absolute paths and file bytes are never returned.

`delete` requires an explicit conversation ID and rejects active turns. `clear`
requires `--confirm`, optionally accepts an ISO-8601 `--before` cutoff, rejects
the whole operation if any targeted conversation is active, and prints
`{"cleared": <count>}`. Deleting a local
transcript does not delete its Claude/Codex session. A linked scheduled run keeps
a durable local-deletion state so reopening it cannot silently re-import the
transcript. Managed local attachment files are removed with the transcript.
Reads remain available while Rubien is running; delete/clear returns the stable
`assistant-execution-busy` error when another app/CLI process owns Assistant
execution for that library.

## mcp

Run a **Model Context Protocol (MCP) server over stdio**, exposing Rubien's
full library API as MCP tools. This is the in-app Assistant sidebar's library
channel — the coding-agent runtime (Claude Code / Codex) connects to it to
read and, after approval, update the library — and a **Node-free**
replacement for the `rubien-mcp-server` npm package: the tool names, input
schemas, and outputs mirror it exactly, so the two are drop-in interchangeable.
Available on macOS **and** Linux.

```bash
# Full catalog (the app does this automatically and cards writes):
claude mcp add rubien -- rubien-cli mcp

# Explicit read-only integration:
claude mcp add rubien-readonly -- rubien-cli mcp --read-only

# Or drive it by hand — newline-delimited JSON-RPC 2.0 on stdio:
printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"rubien_get_reference","arguments":{"id":1}}}' \
  | rubien-cli mcp --read-only
```

| Option | Type | Default | Description |
|---|---|---|---|
| `--read-only` | Flag | off | Register only the 18 read-only tools. Without the flag, register all 35 tools (18 reads + 17 writes). |

**Protocol.** Speaks JSON-RPC 2.0 over stdio (newline-delimited messages, one
per line): `initialize` (echoes the client's `protocolVersion`, advertises the
`tools` capability and `serverInfo`), `tools/list`, `tools/call`, and `ping`.
Notifications (`notifications/initialized`, etc.) get no response. Unknown
methods return error `-32601`; unknown tools return `-32602`. Diagnostics go to
stderr; stdout carries only protocol messages.

**Tools.** The native catalog mirrors the npm server's 35-tool catalog. Read tools carry `readOnlyHint: true`; writes carry
`readOnlyHint: false`; destructive mutations also carry
`destructiveHint: true`. `--read-only` filters this catalog to the 18 reads.

| Surface | Tools |
|---|---|
| References | `rubien_search_references`, `rubien_list_references`, `rubien_get_reference`, `rubien_create_reference`, `rubien_update_reference`, `rubien_delete_reference` |
| Properties + options | `rubien_list_properties`, `rubien_create_property`, `rubien_update_property`, `rubien_delete_property`, `rubien_create_option`, `rubien_update_option`, `rubien_delete_option` |
| Saved views | `rubien_list_views`, `rubien_create_view`, `rubien_update_view`, `rubien_delete_view` |
| Citations + export | `rubien_cite`, `rubien_list_styles`, `rubien_export` |
| PDFs + reading | `rubien_get_pdf_info`, `rubien_render_pdf_page`, `rubien_download_pdf`, `rubien_read_text`, `rubien_read_annotations`, `rubien_grep_text` |
| Activity | `rubien_reading_activity` |
| Sync | `rubien_get_sync_status` (the backing CLI command is Mac-only; a Linux call returns an in-band error) |

`rubien_search_references` accepts optional `scope: "everything" | "papers" | "notes"`
in both the native and npm MCP servers. It forwards to `search --scope` and is
mutually exclusive with a non-empty `in` list. Omitting it preserves legacy FTS
behavior and the same reference-array response. Scoped search requires CLI
build 46 or newer.

The two potentially long intake calls, `rubien_create_reference` and
`rubien_download_pdf`, have a five-minute child timeout; other calls retain the
60-second default. Advertised JSON-schema types, enums, bounds, required fields,
and unknown-field rules are enforced before the child launches. Captured stdout
and stderr are each capped at 32 MiB. `rubien_export` accepts either ordered
`ids` or a saved `view` (never both), plus `format`; omitting both scopes keeps
whole-library behavior. `rubien_render_pdf_page` returns an MCP
`image` content block plus text metadata; BibTeX/RIS exports use the npm-compatible
`{format,text}` envelope.

**Errors.** A tool whose backing command exits non-zero (e.g. a missing
reference, a reference with no attached PDF) returns a normal result with
`isError: true` and the CLI's complete stderr payload as text — including every
field in a structured JSON error envelope — not a protocol error, so the agent
sees it in-band. Missing/invalid arguments surface the same way.

**Library selection.** Like every other subcommand, the server resolves the
library via `RUBIEN_LIBRARY_ROOT` / the standard storage-root order; the
running app sets `RUBIEN_LIBRARY_ROOT` so the server reads the app's live
library. Each `tools/call` runs the corresponding `rubien-cli` subcommand as a
child process. JSON outputs pass through directly; image rendering and text
exports are shaped into the same MCP content envelopes as the npm server.

---

## sync status

**Mac-only.** The subcommand is not registered on Linux builds (CloudKit doesn't exist there); `rubien-cli sync --help` returns "unknown subcommand".

Prints iCloud sync state as JSON. Never instantiates the CloudKit sync
engine — reads `syncState` / `tombstone` / `syncSession` tables directly
and probes entitlement / iCloud availability via OS-level APIs. Safe to
run while the app is using the library (acquires and releases the sync
file lock only to read `appLockHeld`). The default command performs no PDF
filesystem scan. Add `--check-pdf-files` for an explicit materialization check
against this library's resolved PDF directory.

### Example

```bash
$ rubien-cli sync status
{
  "appLockHeld" : false,
  "baselineState" : "complete",
  "containerIdentifier" : "iCloud.com.rubien.app",
  "dirtyByEntityType" : { "reference" : 3, "tag" : 0 },
  "enabled" : true,
  "entitlementPresent" : true,
  "iCloudAccountAvailable" : true,
  "identity" : {
    "blockedDeleteCount" : 0,
    "blockedSaveCount" : 2,
    "ambiguousPDFIdentityCount" : 0,
    "contradictoryIntentCount" : 0,
    "fullHistoryReplayPending" : false,
    "identityCountsByEntityType" : {
      "reference" : { "compoundOrNatural" : 0, "legacy" : 41, "uuid" : 6 }
    },
    "identitySchemaVersion" : 13,
    "ineligibleLegacyTombstoneCount" : 0,
    "invalidRemoteRecordCount" : 0,
    "missingPDFCacheUploadCount" : 0,
    "preservedOrphanSyncStateCount" : 0,
    "pushInFlightCount" : 0,
    "quarantinedRecordCount" : 0,
    "removableOrphanSyncStateCount" : 0,
    "stalePDFIdentityCount" : 0,
    "unpublishedLiveEntityCount" : 0,
    "unresolvedGlobalForeignKeyCount" : 0,
    "writerUpgradeAcknowledgedAt" : null,
    "writerUpgradeAcknowledgedSchemaVersion" : null,
    "writerUpgradeRequired" : true
  },
  "pdfMaterialization" : null,
  "pdfBackfillRemaining" : 0,
  "schemaVersion" : "v14",
  "syncEngineState" : {
    "sidecarExists" : true,
    "sidecarLastModified" : "2026-04-22T14:32:11Z",
    "sidecarPath" : "/Users/.../Rubien/sync-engine-state.bin"
  },
  "tombstoneCount" : { "confirmed" : 12, "unconfirmed" : 0 }
}
```

### Fields

- `enabled` — user's preference value (UserDefaults `"rubien.sync.enabled"`)
- `containerIdentifier` — resolved container ID, with env-var override applied
- `entitlementPresent` — Info.plist entitlement probe
- `iCloudAccountAvailable` — `FileManager.ubiquityIdentityToken != nil`
- `appLockHeld` — non-blocking probe of the sync file lock; `true` means the app is currently using CloudKit
- `baselineState` — `"pending"` or `"complete"`
- `dirtyByEntityType` — per-table count of rows with `isDirty=1`
- `tombstoneCount` — `.confirmed` (server ack'd) vs `.unconfirmed` (pending delete)
- `pdfBackfillRemaining` — count of dirty `referencePDF` sync-state rows. Unlike the staging queue, it remains non-zero until the upload is confirmed by CloudKit.
- `identity` — identity and durable-intent diagnostics. In addition to the v13 UUID migration and writer-gate fields, v14 reports contradictory save/delete intent, in-flight rows, removable and preserved orphan state, unpublished live rows, missing PDF cache rows, and stale/ambiguous PDF identities.
- `pdfMaterialization` — `null` by default. With `--check-pdf-files`, contains `checkedDirtyPDFCount`, `missingCacheCount`, `missingFileCount`, and an `issues` array with each affected `syncId`, filename, and reason. The database snapshot completes before filesystem checks begin.
- `syncEngineState` — sidecar-file metadata
- `schemaVersion` — DB migration version

To inspect blocked PDF bytes without making routine status checks walk the
filesystem:

```bash
rubien-cli sync status --check-pdf-files
```

---

## sync acknowledge-writer-upgrade

**Mac-only.** Releases changes whose legacy-addressable record names could be silently misapplied by Rubien v12. Run it only after every Mac that can write the library is upgraded to v13 or will remain offline. Quit Rubien first so the CLI can acquire the single-writer sync lock.

```bash
rubien-cli sync acknowledge-writer-upgrade \
  --confirm ALL-WRITERS-UPGRADED
```

The acknowledgement is local to this library. It records an audit timestamp and schema version, clears only the writer-upgrade gate, and leaves the mandatory full-history replay state unchanged. Reopening an older writable Rubien afterward is unsafe.

---

## Reference JSON Shape

All commands that return references use this structure:

```json
{
  "id": 42,
  "syncId": "6f29e739-25d1-4a7f-a043-b878bf6ec868",
  "title": "Attention Is All You Need",
  "authors": "Ashish Vaswani, Noam Shazeer, ...",
  "year": 2017,
  "journal": "Advances in Neural Information Processing Systems",
  "volume": "30",
  "issue": null,
  "pages": null,
  "doi": "10.48550/arXiv.1706.03762",
  "url": "https://arxiv.org/abs/1706.03762",
  "siteName": "arxiv.org",
  "abstract": "The dominant sequence transduction models...",
  "referenceType": "Conference Paper",
  "dateAdded": "2024-01-15T10:30:00Z",
  "dateModified": "2024-01-15T10:30:00Z",
  "pdfPath": "abc-1706.03762.pdf",
  "notes": null,
  "isbn": null,
  "issn": null,
  "publisher": null,
  "language": "en",
  "edition": null,
  "readingStatus": "unread",
  "lastReadAt": "2026-05-12T15:30:00.000Z",
  "readCount": 3,
  "customProperties": [
    {"propertyId": 17, "name": "Status", "type": "singleSelect", "value": "doing"},
    {"propertyId": 18, "name": "Tags2",  "type": "multiSelect",  "value": "[\"ml\",\"nlp\"]"}
  ]
}
```

`customProperties` is always present (may be an empty array). Each entry corresponds to a **non-default** property definition that has a value set on this reference; built-in fields like `year` and `doi` live at the top level. For `multiSelect`, `value` is a JSON-encoded `[String]` literal — decode it client-side.

`id` remains the device-local numeric selector accepted by CLI commands. `syncId` is the additive, stable cross-device identity used by CloudKit; it may be a lowercase UUID for a new row or a canonical decimal string retained by a proven legacy record.

`pdfPath` is the **local filename** of the attached PDF (relative to the library's PDF storage directory), resolved per-device through `pdfCache`. Compose it with the library's PDF directory (printed by `rubien-cli sync status` or visible in Settings) to get an absolute path. The field is `null` when this device has no materialized PDF for the reference — it may still arrive via sync.

`lastReadAt` is the most-recent reader-open timestamp (ISO-8601), stamped automatically whenever the PDF or web reader opens the reference. The field is **omitted entirely** (not `null`) when the reference has never been opened in a reader post-v4 — Swift `Date?` semantics. Sort or filter by it via the standard sort/filter DSL (key: `"lastReadAt"`).

`readCount` is the count of distinct reading sessions. Each reader open bumps the counter at most once per ~10-minute window (so quick-toggle flows don't inflate it). Always present in JSON; `0` for references that haven't been opened. Sort or filter by it via `"readCount"`.

`siteName` is the source-site name for a clipped web reference (e.g. `"arxiv.org"`, `"thinkingmachines.ai"`). Omitted entirely (not `null`) for references that aren't web clips. `webContent` (the extracted body) is **not** included in this DTO — fetch it via `rubien-cli read text <id>` to keep `list`/`search`/`export` payloads predictable in size.

---

## Reference Types

Valid values for `--type`:

```
Journal Article, Conference Paper, Book, Thesis, Web Page, Markdown, Other
```


## Reference attachments (local only)

Attachments belong to one reference and have stable UUIDs independent of the main
PDF or web content. UI, CLI, and MCP use the same Core store and byte limits:
**250 MiB for PDF** (262144000 bytes), **50 MiB for UTF-8 Markdown** (52428800 bytes).
Files are copied into managed storage. Duplicate kind/hash pairs on the same
reference are skipped; original bytes and filenames are retained after renaming.

```sh
rubien-cli attachment list 42
rubien-cli attachment add 42 -- /path/supplement.pdf /path/notes.md
rubien-cli attachment add 42 --name "CVPR 2026 Supplementary Material" -- \
  https://openaccess.thecvf.com/content/CVPR2026/supplemental/Foo_CVPR_2026_supplemental.pdf
rubien-cli attachment status <attachment-uuid>
rubien-cli attachment retry <attachment-uuid>
rubien-cli attachment read <attachment-uuid> --pages 2-4 --max-chars 50000
rubien-cli attachment read <attachment-uuid> --start 0 --max-chars 50000
rubien-cli attachment export <attachment-uuid> --output /path/copy.pdf
rubien-cli attachment rename <attachment-uuid> --name "Supplementary methods"
rubien-cli attachment remove <attachment-uuid>
```

`list` returns an array of status objects; `status`, `retry`, `rename`, and `remove` return
one status object. Each contains:

- `attachment`: `syncId`, optional local `id`/`referenceId`, global `referenceSyncId`,
  `kind`, `originalFilename`, `displayName`, `byteCount`, `contentHash`,
  `dateCreated`, `dateModified`, and optional `deletedAt`.
- `localAvailability`: `available`, `unavailable`, `removed`, or `error`. `list`
  checks file existence, regular-file type, and size without hashing every file.
  Explicit `status`, reading, and export verify content hashes (or reuse a matching
  in-process file signature). `error` carries a diagnostic when a check fails.
- `syncStatus`: `notEnabled`, `catchingUp`, `pendingDownload`, `pendingUpload`,
  `synced`, `removed`, or `error`, based on the active sync session. Attachment
  sync remains opt-in for Development verification (`RUBIEN_ENABLE_ATTACHMENT_SYNC=1`).
- `pendingUpload`: retained upload intent, **not** a successful cloud upload.

`add` returns one result per input: `{file, outcome, status?, error?}`, where `file`
echoes the input and outcome is `added`, `duplicate`, or `error`. Batch completion
exits successfully even when individual inputs fail; inspect every result. Other
command failures return nonzero and a JSON error on stderr. An empty batch is a
usage error.

Each input is a local path or an explicit `http://` / `https://` URL. URLs must name
a direct `.pdf`, `.md`, or `.markdown` file; they download through the same checks as
`create` (PDF content type and magic bytes, Markdown content type and UTF-8, GitHub
`/blob/` → `raw=1`) into a temporary directory that is removed afterwards. HTTP
errors and non-PDF payloads (for example an HTML sign-in page served at a `.pdf`
URL) are per-input `error` results. Duplicate detection runs after the download, so
a repeated URL reports `duplicate`. `originalFilename` is the URL's basename.

`--name <display>` sets the display name (trimmed; 1–255 characters, no NUL) and
requires exactly one input; with more inputs it is a usage error, and an invalid
name fails before any download. Without it the display name is the filename. A
`duplicate` result returns the existing attachment unchanged, including its name.
`.markdown` files are accepted as Markdown.

`read` returns the attachment UUID and source plus the existing reading shapes:
PDF has `pageCount`, `selection`, `pages`, `truncated`, and `hasTextLayer`; Markdown
has `content`, `contentLength`, `start`, `returnedChars`, and `truncated`. PDF uses
one-based page ranges and truncates at page boundaries, always including one page
when available. Markdown uses zero-based character offsets and excludes a UTF-8
BOM from readable text. `--max-chars` defaults to 50000 and accepts 1–500000.
`--start` is Markdown-only; `--pages` is PDF-only. Missing or modified files fail
without substituting the parent document. Reads never download files.

`export` writes original bytes and returns `{attachmentSyncId, output}`. It refuses
existing files and library-owned paths. `remove` retains removal markers and bytes
for later sync reconciliation; it removes the attachment from active lists and
closes its reader. It never deletes the parent reference.

Native and npm MCP expose matching `rubien_attachment_list`, `rubien_attachment_add`,
`rubien_attachment_status`, `rubien_attachment_retry`, `rubien_attachment_read`, `rubien_attachment_export`,
`rubien_attachment_rename`, and `rubien_attachment_remove` tools. List/add use
`referenceId`; other tools use the attachment UUID in `id`. Add accepts `files`
(local paths or HTTP(S) file URLs) and an optional `name` (string, 1–255 characters,
forwarded as `--name` and requiring exactly one entry in `files`); add allows 300 s
for downloads. Read accepts `pages`, `start`, `maxChars`; rename accepts `name`; export
accepts `output`. Add, retry, export, rename, and remove require the existing write
approval path; remove is marked destructive. The read-only server exposes only
list/status/read. These tools require a CLI build containing the attachment
commands; URL inputs and `name` need a CLI build that includes them (the npm
server's `MIN_CLI_BUILD` is raised to that build when it ships).

`attachment retry` resets backoff and retries recovery lookups for that attachment
in the active account scope. It does not enable sync or recreate a missing,
previously acknowledged annotation. The running app processes the durable jobs
on its next sync cycle; CLI reads never initiate network downloads. Removal
keeps metadata markers. Managed bytes are deleted only after iCloud acknowledges
the parent marker and readers/uploads release their file leases.
