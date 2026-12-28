# Changelog

All notable changes to SequelPG will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Changed
- Content shows rows while the count is still loading. Page jumps and the page total become available when the count arrives.
- Changing the page size resets pagination only when you choose a different size.

### Fixed
- Switching tabs during a write keeps the other tab's selection and draft intact. Deletes refresh rows without waiting for a count.
- Maintenance commands remain successful if counting rows fails. Inserts can reach a new last page after an empty page.
- Structure keeps available indexes, constraints, triggers and partitions if one metadata request fails.
- Content keeps each open tab's row count, preserves foreign-key filters when column metadata is unavailable, and keeps the current page if the next page fails to load.
- A failed row count after an insert or delete no longer reports a failed write or prevents the page from refreshing.
- Structure column edits save on Return. Esc, clicking away, or opening another editor discards the draft. Empty defaults display an em dash.

## [0.4.0] - 2026-11-18

### Added
- **MCP server for AI assistants.** Claude Code, Claude Desktop, Cursor and other Model Context Protocol clients can browse schemas and run read-only queries on the connections you share. Turn it on in **Settings → MCP**, set **MCP Access** to Read-only on each connection the assistant may use, and click **Add** next to your client. Tools: list connections, databases, schemas and objects; describe a table; get an object's DDL; run a query; explain a query.
- **Queries from assistants are read-only.** Only one `SELECT`, `WITH`, `VALUES`, `TABLE`, `SHOW` or `EXPLAIN` statement runs per call, in a read-only transaction that is always rolled back, with a 30-second timeout and a row limit. Superuser roles and roles that can run programs or read and write files on the server are refused; share connections that use a role with only the privileges the assistant needs. For local development databases, a connection can opt in with **Read-only, allow superuser**.
- **SequelPG asks before a new assistant uses your connections**, and lists the allowed ones in Settings, where you can revoke them. Connections stay off for assistants until you share them. Passwords never leave SequelPG, and the sharing settings are kept in the Keychain.

### Fixed
- **A `--` comment in the SQL editor now ends at a carriage return**, as in PostgreSQL, so scripts with CR line endings split into statements correctly.

## [0.3.12] - 2026-11-18

### Added
- **CA certificate file per connection.** Verify CA and Verify Full can check the server against your own CA (PEM) instead of the system trust store. The file is also passed to `pg_dump` and `psql` for export and import.
- **"Don't verify server certificate"** for SSL Mode Prefer and Require: the connection is encrypted, but the server's identity isn't checked. Use it for self-signed certificates.
- **Scripts with several statements.** Run executes the statements in the editor in order on one connection and shows the last result; it stops at the first failing statement. Semicolons inside strings, quoted identifiers, dollar-quoted bodies, comments and `BEGIN ATOMIC … END` bodies don't split a statement.
- **Affected-row counts** for INSERT, UPDATE, DELETE, MERGE and COPY.

### Changed
- **Prefer and Require verify the server certificate again** unless "Don't verify server certificate" is on. If a self-signed server stops connecting, choose its CA certificate or turn that option on. Prefer still falls back to an unencrypted connection when SSL fails.

### Fixed
- **Stop cancels the statement on the server** with `pg_cancel_backend`, instead of leaving it running until it finished or timed out.
- **Plain-SQL dumps from `pg_dump` 17+ import into PostgreSQL 16 and older.** The `SET transaction_timeout` line in the dump header now runs only on servers that have the setting.
- **Verify Full through an SSH tunnel** checks the certificate against the database host name instead of the local tunnel address.
- **Timestamps keep their microseconds** instead of being rounded to milliseconds.
- A query no longer hangs when the server closes the session; it fails with an error.

## [0.3.10] - 2026-10-23

### Fixed
- **SSL Mode Prefer and Require now behave like `psql`** ([#3](https://github.com/mihailShumilov/SequelPG/issues/3)). Prefer and Require no longer verify the server's certificate, so servers with self-signed certificates connect; to verify the certificate, use Verify CA or Verify Full. As in libpq, Prefer retries without SSL when the SSL attempt fails, for example when `pg_hba.conf` only allows unencrypted connections.
- **Connection errors say what went wrong.** A failed connection or Test used to show "The operation couldn't be completed. (ConnectionPoolError error 1.)" after about a minute. It now fails within a second with the cause and, where it helps, the setting to change: the server doesn't accept SSL (try Prefer or Off), its certificate couldn't be verified (try Require), `pg_hba.conf` requires or refuses SSL from this host, the password was rejected, the database doesn't exist, or the host and port couldn't be reached.

## [0.3.9] - 2026-10-23

### Fixed
- **Switching saved connections on the start page** ([#11](https://github.com/mihailShumilov/SequelPG/issues/11)). A single click on another connection in the sidebar now selects it and shows its settings. Before, the click was swallowed and the selection stayed put. Double-clicking a connection (or pressing Return) connects to it without overwriting another saved connection with its settings, and unsaved edits are always saved to the connection they were made in.

## [0.3.8] - 2026-10-21

### Added
- **Connections menu in the toolbar.** Next to the connection name: Edit Connection…, Disconnect, any saved connection to open in a new tab, and New Connection Tab.
- **Edit Connection…** (File menu or the Connections menu) edits the live connection's saved settings. **Save** keeps the session running; **Save & Reconnect** applies the changes right away.
- **File ▸ Open Connection in New Tab** lists saved connections and connects in a new tab straight away.

### Changed
- File menu items now say what they open: **New Connection Window** (⌘N) and **New Connection Tab** (⌘T).
- The start page shows a hint that ⌘T opens another connection in a new tab.

## [0.3.7] - 2026-10-21

### Fixed
- **Array values with newlines, tabs, a literal `"NULL"`, or padded text were corrupted by the field editor.** Saving an element containing a newline stored `n` instead of the line break (likewise tabs and carriage returns); a quoted `"NULL"` string element was read back as a real NULL; and quoted elements lost their leading/trailing spaces. Array elements now round-trip exactly, and the array editor shows and edits multi-line elements.
- **Dropping operators, aggregates, and overloaded routines from the sidebar.** Operators are now listed with their argument types (`===(integer, integer)`), so each overload is its own entry and can be dropped — previously every operator drop failed. Aggregates with arguments and functions whose argument types have unusual names can be dropped too. The exact object to drop is resolved from the server's catalog and dropped in the same transaction, on the same database, so switching databases mid-drop or a custom `search_path` can no longer hit the wrong object; a name that no longer exists or matches several overloads is refused instead of guessed. Function and operator signatures in the sidebar now always schema-qualify non-built-in types (`f(public.mytype)`), so overloads that differ only by a type's schema stay distinct. The drop confirmation now warns that dependent objects are dropped too. Every drop now checks, inside its transaction, that the connection is still on the database shown in the sidebar. The Definition pane and Run sheet also resolve the overload the sidebar lists, even after a `SET search_path` in a query tab.

## [0.3.6] - 2026-09-15

### Changed
- **Native macOS shell.** The window is now a standard `NavigationSplitView`: a real sidebar (collapsible with the toolbar button or ⌃⌘S, resizable with the native divider, vibrant background), the main area, and a native trailing **Inspector** (⌥⌘I) — replacing the hand-rolled column layout and resize handle. The window title shows the connection name and the current database.
- **Mode switcher in the toolbar.** Structure / Content / Definition / Query / Diagram are a segmented control in the window toolbar (⌘1–⌘5), as in Sequel Pro/Ace, instead of an in-content tab strip. Modes that need an object show a native empty state instead of being disabled.
- **Native window tabs.** ⌘T opens a new connection as a macOS window tab of the current window; the system tab bar handles reordering, tearing off into its own window, and merging. The custom in-window tab bar is gone. Closing a tab or window disconnects its session.
- **System colors and fonts throughout the chrome.** Sidebar, toolbars, bars, sheets, lists, and labels use the system semantic colors and SF Pro, so Light/Dark and the user's accent-color choice are respected (the lime accent remains the app's own `AccentColor` for the “multicolor” setting). Monospaced type and the syntax palette are reserved for SQL, DDL, identifiers, and values. Roman-numeral kickers, dotted rules, and decorative key-cap chips are gone.
- **Full menu bar.** New **Database** menu (Refresh ⌘R, New Database…, New Schema…, Extensions…, Roles & Privileges…, Function Library…, Disconnect ⇧⌘W) and **Query** menu (Run ⌘↩, Stop ⌘., Explain ⌥⌘E, Explain Analyze ⌥⇧⌘E, Beautify ⇧⌘F, Clear ⌘K). **View** gains the five modes, Show/Hide Inspector, Show/Hide Query History (⇧⌘Y), Show Advanced Objects, and Appearance. Every command targets the key window only. **Edit ▸ Find** (⌘F) filters rows on the Content tab and opens the editor's native find bar elsewhere; Find Next/Previous and Use Selection for Find work in the editor.
- **Sticky mode.** Selecting another object in the sidebar keeps the current mode instead of jumping to Structure, so you can browse tables while writing a query (their columns feed autocompletion). The first object opened still switches to Structure/Definition. Structure and Content fall back to Definition for functions, types, and other non-relations.
- **Sidebar.** A filter field in the sidebar's bottom bar narrows the tree to matching objects (matching categories expand automatically); the create menu (+) and sidebar options (Show Advanced Objects, Refresh) sit next to it. Double-click a database to switch to it.
- **Object tabs** are native-looking chips with a context menu: Close Tab, Close Other Tabs, Close All Tabs.
- **Content.** Inserting a row opens a form listing every column with its type, NOT NULL, default hint, and the required columns called out — replacing the inline row whose fields never lined up with the grid's columns. The bottom bar is a compact Finder-style status bar; the filter bar's Apply/Clear/Show SQL buttons enable only when a condition is usable. Empty states use the native `ContentUnavailableView`.
- **Query.** Native toolbar buttons (Run/Stop, Explain, Analyze, Beautify, Clear), one status bar under the grid (row count, cap notice, editable hint, Export, timing) instead of the duplicated header meta, and a working **Messages** tab showing the last statement's outcome (rows affected/returned, timing, full error text). Errors show in a dismissable inline banner.
- **Structure.** Editing a column's name, type, or default is now a **double-click** (a single click only selects the row), so a stray click can no longer issue `ALTER TABLE`; the compact header shows the object, schema, row and column counts. Right-click a column to drop it.
- **Sheets.** Extensions, Roles, Function Library, Export, Import, and every create/add sheet share one layout: title, grouped form, Cancel/primary buttons bottom-right (no more “Done” in headers). Type fields accept any custom type and offer common ones in a menu, replacing the picker-plus-text-field pair. Roles shows role flags as tags; Extensions shows installed/available counts.
- **Settings** is split into General (Appearance), Editor (completion, query timeout, and a new **editor font** family/size — SF Mono, JetBrains Mono, or Menlo, 10–20 pt, applied live to the SQL editor and Definition view), and Tools (PostgreSQL client binaries).
- The start page is a sidebar of saved connections (with filter, +/− bar, Duplicate in the context menu) and a grouped settings form with native Test Connection / Connect buttons; validation and test results appear as inline banners.

### Fixed
- **EXPLAIN / EXPLAIN ANALYZE failed on non-trivial plans** (“The data couldn't be read because it isn't in the correct format”). The plan JSON was passing through the 10 000-character cell display cap, so any plan over that size — partitioned tables, wide joins — was truncated before parsing. EXPLAIN now reads its output whole.
- ⌘F, ⇧⌘Y, Export and Import no longer act on every open connection at once; they target the key window.
- The Disconnect command (⇧⌘W) documented in the README now exists.
- Beautify has the ⇧⌘F shortcut the empty state advertised.
- The Messages tab in query results, previously a no-op, shows the execution transcript.

### Removed
- The unused modal connection form and the unused connection list view.

## [0.3.5] - 2026-06-10

### Added
- **CSV / JSON result export.** A new **Export ▾** menu in the query-results footer and the content tab's pagination bar writes the rows currently shown to a `.csv` (RFC 4180 quoting, NULL as an empty field) or `.json` (array of objects, NULL as `null`, duplicate column names suffixed `_2`, `_3`…) file.
- **Configurable query timeout with a Stop button.** Settings ▸ SQL Editor gains a **Query timeout** picker (5 s – 5 min, or **No limit**) that applies to Run, Explain/Analyze, and content-page loads. While a statement runs the **Run** button becomes **Stop** (⌘.) and cancels the in-flight query; a stopped query reads as *Cancelled* rather than as a failure.

### Fixed
- `statement_timeout` is now set, used, and reset on the *same* pooled connection — previously the `SET` could land on a different connection than the query it was meant to guard — and the reset uses `RESET statement_timeout` so a role/database-level default isn't stomped to 0.
- Rapid filter / sort / pagination clicks no longer race each other: content-page loads cancel the previous in-flight fetch, and a load that finishes after a tab switch can no longer write the old tab's rows into the newly opened one.
- Function metadata and DDL lookups now resolve functions whose schema or name needs quoting (CamelCase, spaces); the `regprocedure` cast input was previously built unquoted and the lookup failed.

## [0.3.3] - 2026-05-27

### Added
- **Entity-relationship diagram (ERD).** A new **Diagram** main tab (⌘5) draws the selected schema as an interactive entity-relationship diagram: each table is a card listing its columns with primary-key and foreign-key markers, and foreign keys are drawn as **rounded right-angle connectors** that route *around* other tables (never through them), spread across parallel lanes to reduce crossings, and meet each card on a distributed point along its side, with an arrowhead toward the referenced table and a one-to-one / many-to-one cue. **Hover a relationship line to highlight it.** Pick the schema from the in-tab picker. The diagram **fits to the window** when you open the tab (and via a fit button). **Drag** tables to arrange them, **pinch / zoom / fit controls** to scale, **drag the background** to pan, **double-click** (or right-click) a table to collapse it to a header, and **hide** tables you don't want to see (with **Show All** to bring them back). **Auto Layout** arranges the diagram with a force-directed algorithm that clusters related tables together and keeps relationship lines short and largely un-crossed. Your arrangement — positions, collapsed/hidden state, and zoom — is **saved per schema** and restored next time. **Export** the diagram as **PNG** (1×/2×/3×), **SVG** (scalable vector), or **PDF**.

## [0.3.2] - 2026-05-26

### Added
- **Database export with full `pg_dump` options.** A new **Export Database…** command (Database-tools toolbar menu, or **File ▸ Export Database…** / ⇧⌘E) opens a sheet covering the breadth of `pg_dump`: output **format** (Plain SQL, Custom, Directory, Tar) with per-format **compression level**; **contents** (schema + data / schema only / data only); **schema selection** (all or a checklist of the live schemas); **ownership & privileges** (`--no-owner`, `--no-privileges`); **restore preamble** (`--clean`, `--if-exists`, `--create`); **data representation** (`--inserts`, `--column-inserts`); and options for comments, large objects, identifier quoting, tablespaces, and verbose progress. Live tool output streams into the sheet and a **Show in Finder** action reveals the result.
- **SQL file import into the active database.** A new **Import SQL File…** command (toolbar menu, or **File ▸ Import SQL File…** / ⇧⌘I) runs a chosen `.sql` file through `psql`. Each import asks for its safety behaviour up front — **run in a single transaction** (atomic; rolls back on any error) and **stop on first error** (`ON_ERROR_STOP`) — with a clear warning that statements run against the live connection.
- **PostgreSQL client-tools location in Settings.** Export/import shell out to your installed `pg_dump` / `psql` (the app is non-sandboxed, like the SSH-tunnel feature). They're auto-detected across Postgres.app, Homebrew (arm64 + Intel), and the EDB installer; Settings ▸ General shows the detected paths and lets you point at a custom `bin` directory.

## [0.3.0]

### Added
- **Light theme with auto-switching.** The app now ships both a light and a dark palette and respects the system Light/Dark setting by default. Pick **Auto / Light / Dark** under the new Settings window (⌘,) or the **Appearance** menu under the app menu — Auto follows macOS and switches live when the system toggles. Existing chrome (sidebar, tabs, results grid, SQL editor, syntax highlighting, type pills) all resolve to the new light palette: warm cream canvas (`#FAF6EC`), warm-charcoal ink, and a deeper phosphor-lime accent tuned for legibility on cream.

### Changed
- **Typography is now JetBrains Mono throughout.** Replaced the Instrument Serif italic display face with bold JetBrains Mono at the same sizes. A developer tool reads better with a single typographic identity than with an editorial serif. `appDisplayItalic(_:)` / `Theme.serifItalic(_:)` were renamed to `appDisplay(_:)` / `Theme.display(_:)`. Bare `.italic()` modifiers were removed; NULL cells now render as `‹NULL›` with the same dim color cue and no italic.

### Added
- **Smarter SQL autocomplete.** Suggestions are now ranked JetBrains-style: case-insensitive **prefix matches win outright** (`SELECT` always beats `SECURITY` for `sele`, no matter how short the partial is); fuzzy subsequence matching (`usp` → `user_profile`) only fires as a fallback when nothing prefix-matches. The top match is pre-selected so Tab / Return commits it immediately without arrow-down. Triggers after 2 characters. Each row carries a category suffix — `users  ·  table`, `user_id  ·  int4  ·  PK`, `SELECT  ·  keyword`, `upper  ·  upper(string)` — so you can tell columns, tables, schemas, functions, and keywords apart at a glance.
- **Context-aware completion.** A lightweight pass over the tokens preceding the cursor figures out which clause the user is in — after `FROM` / `JOIN` / `UPDATE` / `INSERT INTO` the popup biases toward tables and views; after `SELECT` / `WHERE` / `ON` / `GROUP BY` / `ORDER BY` / `SET` / `RETURNING` it biases toward columns; inside `INSERT INTO tbl (...)` it lists column names. Qualifier detection (`tablename.partial`) restricts column suggestions to that table when its metadata is known.

### Fixed
- Query editor toolbar buttons no longer wrap vertically (one character per line) when the new Explain / Analyze buttons make the row wider than the container. Each button now claims its intrinsic horizontal size, and the connection-status label truncates instead of pushing the layout into a feedback loop.
- Removed the custom NSPanel completion popup. It repeatedly stole key focus from the editor's text view via the responder chain — typed `l` ended up as `Z`, the popup got stuck on stale partials like `SET` for input `select`. Completion now uses NSTextView's native `complete(_:)` popup, which is plainer (no themed chips or lime selection) but participates correctly in input handling. The smart ranking and context detection are unchanged.
- Backspace now corrects queries cleanly. The autocomplete popup only auto-fires when the document *grows* (insertion). On deletion the popup stays out of the way so the user can backspace through a mistakenly committed token without it re-suggesting itself. Cmd-Z also works again now that completion insertions go through NSTextView's normal undo path instead of a side-channel storage rewrite.

- **Plain-English EXPLAIN / EXPLAIN ANALYZE visualizer.** Two new buttons in the query editor toolbar: **Explain** (free — predicts the plan without running the query) and **Analyze** (runs the query and reports what actually happened). Results render in the existing EXPLAIN tab as a vertical tree of human-readable steps — "Read the whole `orders` table," "Match rows using a hash table," "Sort by `created_at`" — with a one-sentence summary, a metrics row (took / returned / loops / cost), and findings chips that flag bad row estimates, dominant time hogs, filter waste, and Nested-Loop-over-Seq-Scan anti-patterns in plain language. Right-side detail card shows the raw PostgreSQL fields (Sort Method, Hash Cond, buffer counters, etc.) for users who want them.



### Added
- **Editorial app theme.** New `Theme` design system — warm-charcoal canvas (`#14130f`), phosphor-lime accent (`#b9f25a`), Instrument Serif italic headlines for object names and section titles, JetBrains Mono for identifiers / types / counts / SQL. Bundled font files ship in `Resources/Fonts/` and register at app launch.
- **Lime selection across the board.** Sidebar selection, results-grid row selection, primary buttons, tab indicators, the SQL editor caret and active-line gutter all use the lime accent instead of macOS blue. `AccentColor` asset now drives the system control tint.
- **Editorial chrome on every tab.** Italic-serif object titles (`orders`, `users`) above each tab, roman-numeral kicker labels (`i. — definition`, `ii. — connection`), dotted-rule dividers, monospaced row-count meta — translated faithfully from the SequelPG site mockups.
- **Type-pill column headers and inspector rows.** Each column carries a tiny uppercase pill in violet / mauve / amber / cyan depending on whether the type is built-in PG, user-defined, JSON, or temporal.
- **Refined Slonik mark.** New app icon (Option C from the icons design): figurative elephant head with curled trunk, ear, tusk, and eye. Bundled at every macOS AppIcon size from 16px to 1024px.

### Changed
- SQL syntax highlighting palette retuned to match the editorial tokens — keywords in cool blue, functions in violet, strings in rose, numbers in amber, comments in muted ink. The Definition and Query tabs share the same colors.
- Object tabs in the main area now render with a 2px lime top accent on the active tab and a monospaced label, replacing the rounded-pill background.
- Inspector lays out as an editorial card — italic section titles, dotted rules between rows, type-pill keys, monospaced values.
- Connection picker and the in-tab connection form now use roman-numeral sections (`ii. — connection`, `iii. — SSH tunnel`) and a solid lime Connect / Save button.
- Empty states across the app are now italic-serif headlines (`A fresh query.`, `Pick a table.`) with editorial roman-numeral kickers and keyboard-cap chips for the next action.
- Window forces dark color scheme app-wide. Light mode would tear the type colors and is no longer a supported appearance.

## [0.1.13] - 2026-05-12

### Added
- **Run / Call sheet** for functions and procedures. Right-click a routine in the navigator (or use the toolbar button on its Definition tab) to open a focused builder: one row per input parameter with a Value / Expression / NULL / DEFAULT mode picker, live SQL preview, and an inline result pane that shapes itself to the return kind (scalar value box, multi-row grid for `SETOF` / `RETURNS TABLE`, "completed" status for procedures). Trigger functions and aggregates explain themselves instead of producing an invalid call.
- **Full CREATE TABLE in the Definition tab**. Tables now reconstruct their DDL from `pg_catalog`: columns with type / default / identity / generated / NOT NULL, table-level constraints in canonical order, `PARTITION BY` for partitioned parents, secondary `CREATE INDEX` statements (skipping the ones backing constraints), and table / column comments.
- **Syntax-highlighted Definition tab** for every entity type — uses the same tokenizer and colors as the SQL editor instead of plain monospaced text.
- Working **Test Connection** button on the start page detail form and the modal add/edit form. Runs validation, opens a throwaway connection so the active session isn't disturbed, and reports a green success banner or selectable red error message inline.

### Changed
- Navigator selection is applied synchronously so the List binding never sees a stale value, which previously caused parent DisclosureGroups to collapse the moment you clicked a leaf row.
- Disclosure-group **labels** in the navigator (database, schema, category) are now clickable to expand or collapse, not just the chevron.

### Fixed
- PG17+ named NOT-NULL constraints (`contype = 'n'`) are filtered out of the reconstructed CREATE TABLE so the per-column `NOT NULL` isn't duplicated as a `CONSTRAINT … NOT NULL col` line.
- Function-metadata query was returning an empty parameter list. `proargtypes` is an `oidvector` with 0-based indexing; the array was re-aggregated through `unnest WITH ORDINALITY` so PostgresNIO's 1-based-only array decoder accepts it.

## [0.1.11] - 2026-04-19

### Added
- Database-tools sheets: Extensions (list / enable / disable), Roles (`pg_roles` metadata browser), SQL Function Library reference.
- Structure tab now lists Indexes, Constraints, and Triggers with drop confirmations; new Index creation sheet.
- Partitions section for partitioned tables.
- Query History view with `QueryHistoryViewModel` logging every system- and user-issued query (status, duration, row count).
- Result grid rebuilt on AppKit (`DataGridView`): native single-click selection, multi-select, vertical cell dividers, type-aware cell rendering (numeric, money, inet/cidr/macaddr, jsonb, composite types decoded from binary wire format), and richer column headers.
- Dockerized PostgreSQL 18 demo database under `dev-db/` for local testing.

### Changed
- All internal catalog queries use `PostgresQuery` parameter bindings instead of manual quote-doubling.
- `CascadeDeleteBuilder` extracts the SQL-construction path from `executeCascadeDelete` for testability.
- `ConnectionFormModel` consolidates 14 parallel `@State` fields shared by `ConnectionFormView` and `StartPageView`.
- `RowDeleteConfirming` protocol formalizes the delete-row prompt concern shared by table views.
- `decodeCellValue` is table-driven via a `PostgresDataType → decoder` dictionary.
- `ConnectionProfile` drops manual `init(from:)` in favor of `@DecodableDefault` property wrappers.

### Fixed
- First-click row selection, multi-select, and the freeze that could occur when editing `jsonb` cells.
- Composite-type values now render correctly in the results grid.
- Function navigator entries round-trip through `regprocedure` so overload-qualified names survive.
- Type select no longer raises an error toast; aggregate DDL output is no longer truncated; PSQL errors surface with their underlying message instead of an opaque wrapper.
- Skipped `SELECT *` against non-relation objects (composite types, sequences, functions) that produced "cannot open relation" errors.
- Content grid stays mounted during reload to stop the visible blink.
- `float4` decoded as `Double` and `numeric` / `money` decoded from binary to prevent precision loss.

## [0.1.10] - 2026-04-06

### Changed
- Documentation refresh covering the v0.1.9 feature set (Object Definition tab, object CRUD, content filters, type-aware editor).

## [0.1.9] - 2026-04-06

### Added
- Object Definition tab: view DDL/source for views, functions, sequences, types, domains, materialized views, operators, and more.
- Object CRUD: drop any database object (table, view, function, sequence, type, domain, collation, foreign table, FTS objects, operator, etc.) with confirmation dialog.
- Create object sheets: create views, materialized views, functions, sequences, types, and domains from the navigator context menu.
- Generic create sheet for remaining object categories with a raw SQL editor.
- Content filter bar (`Cmd+F`): filter rows by column, operator (contains, equals, not equals, greater/less than, starts/ends with, is null/not null), and value. Supports multi-filter with AND logic and SQL preview popover.
- Type-aware field editor: rich popover editor in the Inspector for JSON (pretty-printed), arrays (indexed list), booleans (toggle), and long text (multi-line). Falls back to inline editing for plain values.
- Inspector type badges: each column value in the Inspector now shows a colored data-type badge (JSON, array, boolean, text).
- Navigator context menus: right-click any object to drop it; right-click a schema to create new objects.
- `getObjectDDL(schema:name:type:)` protocol method for retrieving object definitions from `pg_catalog`.

### Changed
- Non-table objects now default to the Definition tab instead of Structure when selected.
- Content pagination bar includes a filter toggle button with active-filter indicator.
- Inspector value rendering: JSON values show a pretty-printed preview (4-line max), arrays show indexed items (5-item max), booleans show checkmark/cross icons.

## [0.1.8] - 2026-04-06

### Added
- iTerm2-style tabs: Cmd+T opens a new tab within the same window, each with its own independent database connection.
- Hierarchical tree navigator with DisclosureGroups: databases > schemas > object categories > objects.
- 17 pgAdmin-style object categories: Aggregates, Collations, Domains, FTS Configurations, FTS Dictionaries, FTS Parsers, FTS Templates, Foreign Tables, Functions, Materialized Views, Operators, Procedures, Sequences, Tables, Trigger Functions, Types, Views.
- PG version-adaptive categories: Procedures category only shown for PostgreSQL 11+; aggregate/trigger queries adapt to pre-11 catalog schema.
- Server version detection on connect via `SHOW server_version_num`.
- Multi-database browsing: expanding any database in the tree fetches its schemas (switches connection temporarily if needed).
- Create database, schema, and table from the navigator "+" menu.
- Schema editing in Structure tab: add/drop columns, rename, change type, toggle nullable, change default via ALTER TABLE.
- Single-click cell editing with auto-save on focus loss (replaces double-click + Enter).
- In-place cell updates after edit (preserves row order instead of re-fetching).
- `listAllSchemaObjects(schema:)` bulk protocol method for parallel fetching of all object types.

### Changed
- Navigator is now a tree view replacing the flat database/schema pickers.
- AppViewModel is per-tab (no longer owns ConnectionListViewModel); shared ConnectionListViewModel injected via environment.
- Connected sidebar only shows the Navigator tree (connection list removed).
- Cell editing: clicking a cell selects the row and updates the Inspector panel.
- `QueryResult.rows` changed from `let` to `var` to support in-place cell updates.

### Removed
- Flat database and schema picker dropdowns (replaced by tree navigator).
- ConnectionListView from the connected sidebar.

## [0.1.7] - 2026-04-04

### Changed
- Bump minimum deployment target from macOS 13 to macOS 14.4.
- Migrate all ViewModels from `ObservableObject`/`@Published` to `@Observable` with per-property tracking, eliminating unnecessary view re-renders.
- Replace `@EnvironmentObject` with `@Environment(Type.self)` across all views.
- Replace custom `ScrollView`+`LazyVStack` grid with native `Table` using `TableColumnForEach` for dynamic columns and built-in cell reuse.
- Add `ColumnSortComparator` for native Table header sort indicators.
- Update all `onChange(of:)` calls to non-deprecated two-parameter form.

### Removed
- Combine dependency (`objectWillChange` forwarding, `AnyCancellable`).
- Obsolete `objectWillChange` publisher tests.

## [0.1.6] - 2026-03-28

### Fixed
- **Security:** Replace `PSQLError` `String(reflecting:)` hack with structured `serverInfo` API.
- **Security:** SSH password delivery via FIFO instead of temp file on disk.
- **Security:** SSH host key verification changed from `accept-new` to strict.
- **Security:** Keychain items use `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`.
- **Security:** `quoteLiteral` uses `E'...'` escape syntax with backslash safety.
- **Security:** SSH stderr filtered before display; key path validated before launch.
- **Security:** Password cache cleared on disconnect.
- **Security:** Connection-loss SQL states (08xxx) detected and surfaced.
- **PostgreSQL:** `float4` decoded as `Double` to prevent precision loss on round-trip.
- **PostgreSQL:** `reltuples = -1` (never analyzed) falls back to `COUNT(*)`.
- **PostgreSQL:** DML uses typed casts (`quoteLiteralTyped`) for non-text columns.
- **PostgreSQL:** Server-side `statement_timeout` set per query.
- **PostgreSQL:** Schema listing excludes `pg_toast`/`pg_temp` via `NOT LIKE 'pg_%'`.
- **PostgreSQL:** SSH tunnel preserved on database switch (no teardown/rebuild).
- **PostgreSQL:** `ordinal_position` decoded as `Int32` then widened.
- **PostgreSQL:** `DBObject.id` uses null separator to prevent collisions.
- **PostgreSQL:** NOT NULL pre-flight validation in `commitInsertRow`.
- **PostgreSQL:** `parseTableFromQuery` supports Unicode identifiers.
- **PostgreSQL:** Cascade FK query uses `quoteLiteral` instead of manual escaping.
- **PostgreSQL:** Navigator refresh button invalidates introspection cache.

### Added
- SSL `verify-ca` and `verify-full` modes.

### Changed
- **Performance:** Remove `objectWillChange` forwarding; inject child VMs as `@EnvironmentObject`.
- **Performance:** Memoize `sortedResult` with lazy cache and O(1) `originalRowIndex` via index map.
- **Performance:** Guard `selectObject` against re-selection (avoids 12 mutations + 2 DB queries).
- **Performance:** `NavigatorView` `onAppear` only loads if tables are empty.
- **Performance:** Cache `hasPrimaryKey` in `TableViewModel.setColumns`.
- **Performance:** Pre-build `colInfoByName` dictionary in insert row view (O(n) vs O(n²)).
- **Performance:** `SQLEditorView` skips `updateNSView` when metadata is unchanged.
- **Performance:** `ResultsGridView` uses enumerated `ForEach` for proper identity diffing.
- **Performance:** `CellValue` truncation moved to decode time with static `DateFormatter`.
- **Performance:** Focus set directly instead of `DispatchQueue.main.asyncAfter` hack.
- **Code quality:** Extract shared helpers and views to reduce duplication across 36 files.

## [0.1.5] - 2026-03-10

### Added
- SQL editor with token-based syntax highlighting (keywords, strings, comments, numbers, operators).
- Autocompletion from SQL keywords and database metadata (schemas, tables, columns).
- Beautify button that formats queries with proper indentation and auto-quotes mixed-case identifiers.
- New files: `SQLFormatter`, `SQLSyntaxColors`, `SQLTextStorage`, `SQLCompletionProvider`, `SQLEditorView`.

### Fixed
- Empty query results showing "Query executed successfully" instead of column headers when a SELECT returns 0 rows.

## [0.1.4] - 2026-03-01

### Added
- SSH tunnel support via local port forwarding using the system `ssh` binary.
- Key file and password authentication for SSH connections.
- SSH settings on both the start page and the connection form sheet.
- `SSHTunnelService` actor managing SSH process lifecycle.
- SSH passwords stored in Keychain under a separate key per profile.
- Custom app icon (PostgreSQL elephant + `<SQL>`) at all macOS sizes.
- File > Disconnect menu item (`Cmd+Shift+W`) to return to start page.
- `CLAUDE.md` for Claude Code onboarding.

### Fixed
- Start page now uses the actual app icon instead of a generic SF Symbol.
- In-memory password cache eliminates repeated Keychain reads when switching connections.

## [0.1.3] - 2026-02-28

### Changed
- GitHub releases are now published as non-draft.

## [0.1.2] - 2026-02-25

### Added
- GitHub Action to build DMG and publish releases.

## [0.1.1] - 2026-02-20

### Added
- GitHub Action to build DMG and publish releases (initial setup).
- Rebuilt start screen.
- Delete and insert records functionality.
- Edit data in right sidebar.
- Inline data editing.
- Keyboard navigation between data rows.
- Detailed row view.
- Database switcher.

### Fixed
- Type-aware cell decoding and grid layout.
- Preserve active tab on table switch and show empty table columns.
- Single-click connection from connections list.
- HStack layout and unchecked Sendable for stability.
- Propagate nested ObservableObject changes to parent.

## [0.1.0] - 2026-02-15

### Added
- Initial release of SequelPG.
- Connection management with Keychain-backed password storage.
- Database navigator with schema, table, and view browsing.
- Structure tab showing column details.
- Content tab with paginated row browsing.
- Query editor with execution, timeout, and result row limits.
- SSL mode support (Off / Prefer / Require).
- Right inspector panel with object metadata.
