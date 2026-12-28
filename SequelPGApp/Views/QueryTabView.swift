import AppKit
import SwiftUI

/// SQL editor on top, results below. The toolbar holds the run/explain actions
/// (also in the Query menu with their shortcuts); the results pane switches
/// between the data grid, the message transcript, and the EXPLAIN visualizer.
struct QueryTabView: View {
    @Environment(AppViewModel.self) var appVM
    @Environment(QueryViewModel.self) var queryVM
    @Environment(NavigatorViewModel.self) var navigatorVM
    @Environment(TableViewModel.self) var tableVM
    @Environment(EditorPreference.self) var editorPreference

    var body: some View {
        // NSSplitView (behind VSplitView) treats each pane's intrinsic width as
        // a compression floor. Pinning a modest idealWidth keeps the pane's
        // intrinsic width small, so the sidebar and inspector aren't squeezed
        // when the editor toolbar or an empty-state view would rather be wide.
        VSplitView {
            editorArea
                .frame(minWidth: 0, idealWidth: 480, maxWidth: .infinity, minHeight: 120)

            resultsArea
                .frame(minWidth: 0, idealWidth: 480, maxWidth: .infinity, minHeight: 120)
        }
        .alert(
            "Delete Row?",
            isPresented: Binding<Bool>(
                get: { queryVM.deleteConfirmationRowIndex != nil },
                set: { if !$0 { queryVM.deleteConfirmationRowIndex = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) {
                queryVM.deleteConfirmationRowIndex = nil
            }
            Button("Delete", role: .destructive) {
                if let idx = queryVM.deleteConfirmationRowIndex {
                    queryVM.deleteConfirmationRowIndex = nil
                    Task { await appVM.deleteQueryRow(rowIndex: idx) }
                }
            }
        } message: {
            Text("This row will be permanently deleted from the database.")
        }
        .alert(
            "Foreign Key Conflict",
            isPresented: Binding<Bool>(
                get: { appVM.cascadeDeleteContext?.source == .query },
                set: { if !$0 { appVM.cascadeDeleteContext = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) {
                appVM.cascadeDeleteContext = nil
            }
            Button("Delete All", role: .destructive) {
                Task { await appVM.executeCascadeDelete() }
            }
        } message: {
            Text(appVM.cascadeDeleteContext?.errorMessage
                ?? "This row is referenced by other tables. Delete all referencing rows too?")
        }
    }

    // MARK: - Editor

    private var queryIsEmpty: Bool {
        queryVM.queryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var editorArea: some View {
        @Bindable var queryVM = queryVM
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                if queryVM.isExecuting {
                    Button {
                        appVM.cancelRunningQuery()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                            .frame(minWidth: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .help("Cancel the running statement (⌘.)")
                    .accessibilityIdentifier(A11yID.Query.stop)
                } else {
                    Button {
                        appVM.runQueryAction(queryVM.queryText)
                    } label: {
                        Label("Run", systemImage: "play.fill")
                            .frame(minWidth: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(queryIsEmpty)
                    .help("Run the query (⌘↩)")
                    .accessibilityIdentifier(A11yID.Query.run)
                }

                Button {
                    appVM.runExplainAction(queryVM.queryText, analyze: false)
                } label: {
                    Label("Explain", systemImage: "list.bullet.indent")
                }
                .disabled(queryVM.isExecuting || queryIsEmpty)
                .help("Show the planner's predicted plan without running the query (⌥⌘E)")
                .accessibilityIdentifier(A11yID.Query.explain)

                Button {
                    appVM.runExplainAction(queryVM.queryText, analyze: true)
                } label: {
                    Label("Analyze", systemImage: "stopwatch")
                }
                .disabled(queryVM.isExecuting || queryIsEmpty)
                .help("Run the query and report what actually happened (⌥⇧⌘E)")
                .accessibilityIdentifier(A11yID.Query.analyze)

                Divider().frame(height: 14)

                Button {
                    queryVM.beautify()
                } label: {
                    Label("Beautify", systemImage: "wand.and.stars")
                }
                .disabled(queryIsEmpty)
                .help("Reformat the SQL (⇧⌘F)")

                Button {
                    appVM.clearQuery()
                } label: {
                    Label("Clear", systemImage: "trash")
                }
                .disabled(queryIsEmpty && queryVM.result == nil && queryVM.plan == nil)
                .help("Clear the editor and results (⌘K)")
                .accessibilityIdentifier(A11yID.Query.clear)

                Spacer(minLength: 8)

                if queryVM.isExecuting {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.bar)

            Divider()

            SQLEditorView(
                text: $queryVM.queryText,
                completionMetadata: SQLCompletionProvider.Metadata(
                    schemas: navigatorVM.schemas(for: navigatorVM.connectedDatabase),
                    tables: navigatorVM.allLoadedTables,
                    columns: tableVM.columns
                ),
                autocompleteWhileTyping: editorPreference.autocompleteWhileTyping,
                font: editorPreference.editorFont
            )
        }
    }

    // MARK: - Results

    private var resultsArea: some View {
        @Bindable var queryVM = queryVM
        @Bindable var tableVM = tableVM
        return VStack(spacing: 0) {
            HStack {
                Picker("Results", selection: $queryVM.activeResultsTab) {
                    Text("Results").tag(ResultsTabKind.results)
                    Text("Messages").tag(ResultsTabKind.messages)
                    Text("Explain").tag(ResultsTabKind.explain)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier(A11yID.Query.resultsTabs)
                Spacer()
            }
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.bar)

            Divider()

            if let error = queryVM.errorMessage, queryVM.activeResultsTab != .messages {
                InlineBanner(kind: .error, message: error) {
                    queryVM.errorMessage = nil
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(A11yID.Query.errorBanner)
            }

            switch queryVM.activeResultsTab {
            case .messages:
                QueryMessagesView(
                    result: queryVM.result,
                    plan: queryVM.plan,
                    errorMessage: queryVM.errorMessage,
                    isExecuting: queryVM.isExecuting
                )
            case .explain:
                if queryVM.isExecuting, queryVM.plan == nil {
                    runningState
                } else if let plan = queryVM.plan {
                    QueryPlanView(plan: plan)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier(A11yID.Query.planView)
                } else {
                    QueryPlanEmptyView()
                }
            case .results:
                if queryVM.isExecuting, queryVM.sortedResult == nil {
                    runningState
                } else if let result = queryVM.sortedResult {
                    if result.columns.isEmpty {
                        ContentUnavailableView {
                            Label("Command Completed", systemImage: "checkmark.circle")
                        } description: {
                            Text(commandSummary(result))
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier(A11yID.Query.commandCompleted)
                    } else {
                        VStack(spacing: 0) {
                            ResultsGridView(
                                result: result,
                                columns: queryVM.editableColumns,
                                isEditable: queryVM.editableTableContext != nil,
                                onRowSelected: { rowIdx in
                                    appVM.selectRow(index: rowIdx, columns: result.columns, values: result.rows[rowIdx])
                                },
                                onCellEdited: { row, col, text in
                                    Task { await appVM.updateQueryCell(rowIndex: row, columnIndex: col, newText: text) }
                                },
                                sortColumn: queryVM.sortColumn,
                                sortAscending: queryVM.sortAscending,
                                onColumnHeaderTapped: { column in
                                    appVM.toggleQuerySort(column: column)
                                },
                                onDeleteRow: appVM.canDeleteQueryRow ? { rowIdx in
                                    queryVM.deleteConfirmationRowIndex = rowIdx
                                } : nil,
                                pendingDeleteRow: queryVM.deleteConfirmationRowIndex,
                                selectedRowIndex: $tableVM.selectedRowIndex,
                                gridIdentifier: A11yID.Query.grid
                            )

                            BottomBar {
                                Text("\(result.rowCount) row\(result.rowCount == 1 ? "" : "s")")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                    .accessibilityIdentifier(A11yID.Query.rowCount)
                                if result.isTruncated {
                                    Label("Showing the first \(AppViewModel.maxQueryRows.formatted()) rows", systemImage: "exclamationmark.triangle")
                                        .foregroundStyle(.orange)
                                        .accessibilityIdentifier(A11yID.Query.truncated)
                                }
                                if queryVM.editableTableContext != nil {
                                    Text("Editable — double-click a cell")
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                ResultExportButton(result: result, defaultFileName: "query-result")
                                Text("\(Int(result.executionTime * 1000)) ms")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                    }
                } else {
                    ContentUnavailableView {
                        Label("No Results", systemImage: "play.circle")
                    } description: {
                        Text("Run a query (⌘↩) to see its rows here. Explain and Analyze show the plan in the Explain tab.")
                    }
                }
            }
        }
        .background(Theme.bg)
    }

    private func commandSummary(_ result: QueryResult) -> String {
        var parts: [String] = []
        if let affected = result.rowsAffected {
            parts.append("\(affected) row\(affected == 1 ? "" : "s") affected")
        }
        parts.append("\(Int(result.executionTime * 1000)) ms")
        return parts.joined(separator: " · ")
    }

    /// Shown while a statement is executing and there's nothing prior to display.
    private var runningState: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.large)
            Text("Running query…")
                .font(.headline)
            Text("Executing against \(appVM.connectedProfileName ?? "the database"). Press ⌘. to stop.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Transcript of the last execution: status, row counts, timing, and the
/// full error text (unclipped, selectable).
private struct QueryMessagesView: View {
    let result: QueryResult?
    let plan: QueryPlan?
    let errorMessage: String?
    let isExecuting: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if isExecuting {
                    Label("Executing…", systemImage: "hourglass")
                }
                if let errorMessage {
                    Label {
                        Text(errorMessage)
                            .textSelection(.enabled)
                    } icon: {
                        Image(systemName: "xmark.octagon.fill")
                            .foregroundStyle(.red)
                    }
                }
                if let result {
                    if result.columns.isEmpty {
                        Label {
                            Text(commandLine(result))
                        } icon: {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    } else {
                        Label {
                            Text(selectLine(result))
                        } icon: {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                }
                if let plan {
                    Label {
                        Text(planLine(plan))
                    } icon: {
                        Image(systemName: "list.bullet.indent")
                            .foregroundStyle(.secondary)
                    }
                }
                if !isExecuting, errorMessage == nil, result == nil, plan == nil {
                    Text("No messages yet. Run a query to see its status here.")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(.callout, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
        }
    }

    private func commandLine(_ result: QueryResult) -> String {
        var line = "Command completed"
        if let affected = result.rowsAffected {
            line += " — \(affected) row\(affected == 1 ? "" : "s") affected"
        }
        return line + " in \(Int(result.executionTime * 1000)) ms."
    }

    private func selectLine(_ result: QueryResult) -> String {
        var line = "Returned \(result.rowCount) row\(result.rowCount == 1 ? "" : "s")"
        if result.isTruncated {
            line += " (capped at \(AppViewModel.maxQueryRows))"
        }
        return line + " in \(Int(result.executionTime * 1000)) ms."
    }

    private func planLine(_ plan: QueryPlan) -> String {
        if plan.didAnalyze, let exec = plan.executionTime {
            return "EXPLAIN ANALYZE completed — execution \(Int(exec)) ms."
        }
        return plan.didAnalyze ? "EXPLAIN ANALYZE completed." : "EXPLAIN completed (plan only, query not executed)."
    }
}

/// Per-column metadata derived once when a `ResultsGridView` is constructed.
/// Caching here means `cellView` doesn't redo the `String.lowercased()` /
/// type-class lookups for every visible row × column on every reload.
private struct GridColumnMeta {
    let id: Int
    let name: String
    let info: ColumnInfo?
    let headerTitle: String
    let editorKind: FieldEditorKindResolved
    let foreignKey: ConstraintInfo?
}

/// `FieldEditorKind` derives from a cell's value (specifically the long-text
/// branch which inspects character count). For pre-computed column metadata
/// we resolve everything *except* the value-dependent fallback; cells then
/// pick the final kind by checking their own length on the long-text edge.
private enum FieldEditorKindResolved {
    case json
    case array
    case boolean
    /// Plain text: may degrade to `.longText` per cell on the cell's own
    /// length / multi-line content.
    case plainOrLong

    func resolved(forValue value: String) -> FieldEditorKind {
        switch self {
        case .json: return .json
        case .array: return .array
        case .boolean: return .boolean
        case .plainOrLong:
            return value.utf16.count > FieldEditorKind.longTextThreshold || value.contains("\n")
                ? .longText
                : .plain
        }
    }

    init(udtName: String?, dataType: String) {
        if let udt = udtName?.lowercased(), udt.hasPrefix("_") {
            self = .array
            return
        }
        let normalized = dataType.lowercased().trimmingCharacters(in: .whitespaces)
        if normalized == "json" || normalized == "jsonb" {
            self = .json
        } else if normalized == "boolean" || normalized == "bool" {
            self = .boolean
        } else if normalized.hasSuffix("[]") || normalized == "array" || normalized.hasPrefix("_") {
            self = .array
        } else {
            self = .plainOrLong
        }
    }
}

/// Native macOS table-based grid for displaying query results with dynamic columns.
struct ResultsGridView: View {
    let result: QueryResult
    var columns: [ColumnInfo]
    var isEditable: Bool
    var onRowSelected: ((Int) -> Void)?
    var onCellEdited: ((Int, Int, String) -> Void)?
    var sortColumn: String?
    var sortAscending: Bool
    var onColumnHeaderTapped: ((String) -> Void)?
    var onDeleteRow: ((Int) -> Void)?
    let pendingDeleteRow: Int?
    /// Resolves a column name to the FK constraint it participates in, if any.
    /// Drives the inline arrow affordance, the "Jump to <table>" context-menu
    /// item, and Cmd-click navigation. Pass nil to disable FK navigation
    /// entirely (e.g., from the Query tab where FK metadata isn't loaded).
    var foreignKeyForColumn: ((String) -> ConstraintInfo?)?
    /// Invoked when the user activates FK navigation on a cell (via Cmd-click
    /// or the context-menu item). Receives the displayed row and column index.
    var onFKJump: ((Int, Int) -> Void)?
    @Binding var selectedRowIndex: Int?
    @State private var fieldEditorCell: (row: Int, col: Int)?
    /// Accessibility identifier for the underlying NSTableView (UI tests).
    private let gridIdentifier: String?
    private let columnMinWidth: CGFloat = 100
    /// Per-column derived metadata. Indexed by display column position (i.e.
    /// the same index passed to `cellView(rowIdx:colIdx:)`). Computed once at
    /// init so each cell render is a single subscript instead of repeated
    /// `dataType.lowercased()` / set lookups / FK-by-name dictionary walks.
    private let columnMeta: [GridColumnMeta]

    init(
        result: QueryResult,
        columns: [ColumnInfo] = [],
        isEditable: Bool = false,
        onRowSelected: ((Int) -> Void)? = nil,
        onCellEdited: ((Int, Int, String) -> Void)? = nil,
        sortColumn: String? = nil,
        sortAscending: Bool = true,
        onColumnHeaderTapped: ((String) -> Void)? = nil,
        onDeleteRow: ((Int) -> Void)? = nil,
        pendingDeleteRow: Int? = nil,
        selectedRowIndex: Binding<Int?> = .constant(nil),
        foreignKeyForColumn: ((String) -> ConstraintInfo?)? = nil,
        onFKJump: ((Int, Int) -> Void)? = nil,
        gridIdentifier: String? = nil
    ) {
        self.gridIdentifier = gridIdentifier
        self.result = result
        self.columns = columns
        self.isEditable = isEditable
        self.onRowSelected = onRowSelected
        self.onCellEdited = onCellEdited
        self.sortColumn = sortColumn
        self.sortAscending = sortAscending
        self.onColumnHeaderTapped = onColumnHeaderTapped
        self.onDeleteRow = onDeleteRow
        self.pendingDeleteRow = pendingDeleteRow
        _selectedRowIndex = selectedRowIndex
        self.foreignKeyForColumn = foreignKeyForColumn
        self.onFKJump = onFKJump
        let byName = Dictionary(columns.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        columnMeta = result.columns.enumerated().map { idx, name in
            let info = byName[name]
            let headerTitle: String
            if let info {
                let short = ColumnInfo.shortTypeName(dataType: info.dataType, udtName: info.udtName)
                headerTitle = short.isEmpty ? name : "\(name)  ·  \(short)"
            } else {
                headerTitle = name
            }
            return GridColumnMeta(
                id: idx,
                name: name,
                info: info,
                headerTitle: headerTitle,
                editorKind: info.map { FieldEditorKindResolved(udtName: $0.udtName, dataType: $0.dataType) } ?? .plainOrLong,
                foreignKey: foreignKeyForColumn?(name)
            )
        }
    }

    var body: some View {
        DataGridView(
            accessibilityIdentifier: gridIdentifier,
            rowCount: result.rows.count,
            resultRevision: result.revision,
            columns: columnMeta.map { meta in
                DataGridView.Column(
                    id: meta.id,
                    title: meta.headerTitle,
                    rawName: meta.name,
                    minWidth: columnMinWidth
                )
            },
            selectedRowIndex: $selectedRowIndex,
            pendingDeleteRow: pendingDeleteRow,
            sortColumnName: sortColumn,
            sortAscending: sortAscending,
            onSelectionChanged: { idx in
                if let idx { onRowSelected?(idx) }
            },
            onColumnHeaderClicked: { colName in
                onColumnHeaderTapped?(colName)
            },
            onDoubleClick: { rowIdx, colIdx in
                handleCellDoubleClick(row: rowIdx, col: colIdx)
            },
            onDeleteSelected: {
                if let onDeleteRow, let idx = selectedRowIndex {
                    onDeleteRow(idx)
                }
            },
            onCopyRows: copyRows,
            contextMenuItems: { rowIdx, selection in
                buildContextMenuItems(rowIdx: rowIdx, selection: selection)
            },
            renderCell: { rowIdx, colIdx in
                AnyView(cellView(rowIdx: rowIdx, colIdx: colIdx))
            },
            onCmdClick: { rowIdx, colIdx in
                handleCmdClick(row: rowIdx, col: colIdx)
            }
        )
        // Single sheet hosting the rich field editor. Lifted out of the cell
        // view so we don't pay the per-cell popover allocation that froze
        // SwiftUI when there were dozens of columns visible.
        .sheet(isPresented: Binding(
            get: { fieldEditorCell != nil },
            set: { if !$0 { fieldEditorCell = nil } }
        )) {
            if let editing = fieldEditorCell,
               editing.row < result.rows.count,
               editing.col < result.rows[editing.row].count
            {
                fieldEditorSheet(rowIdx: editing.row, colIdx: editing.col, cell: result.rows[editing.row][editing.col])
            }
        }
    }

    /// Cmd-click handler. Returns true only when the click landed on a non-null
    /// FK cell — for any other cell we let NSTableView's default Cmd-click
    /// multi-select behavior run.
    private func handleCmdClick(row: Int, col: Int) -> Bool {
        guard let onFKJump, foreignKeyForColumn != nil,
              row < result.rows.count, col < result.columns.count
        else { return false }
        let colName = result.columns[col]
        guard foreignKeyForColumn?(colName) != nil else { return false }
        let cell = result.rows[row][col]
        guard !cell.isNull else { return false }
        onFKJump(row, col)
        return true
    }

    private func copyRows(_ selection: IndexSet) {
        guard let text = result.tabSeparatedRows(selection) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Builds the row's context menu: copy, FK jumps, edit, delete.
    private func buildContextMenuItems(rowIdx: Int, selection: IndexSet) -> [DataGridView.MenuItem] {
        var items: [DataGridView.MenuItem] = []
        guard rowIdx < result.rows.count else { return items }

        let title = selection.count > 1 ? "Copy Selected Rows as Tab-Separated" : "Copy Row as Tab-Separated"
        items.append(DataGridView.MenuItem(title: title, isDestructive: false) {
            copyRows(selection)
        })

        if let onFKJump {
            // The DataGridView coordinator passes a row index but not a column
            // — its menuNeedsUpdate uses tv.clickedRow only. So we walk the
            // row's cells and offer a Jump item for each FK column that has a
            // non-null value.
            for colIdx in 0 ..< min(result.columns.count, result.rows[rowIdx].count) {
                let colName = result.columns[colIdx]
                guard let fk = foreignKeyForColumn?(colName) else { continue }
                let cell = result.rows[rowIdx][colIdx]
                guard !cell.isNull, let refTable = fk.referencedTable else { continue }
                let captured = colIdx
                items.append(DataGridView.MenuItem(
                    title: "Jump to \(refTable) via \(colName)",
                    isDestructive: false
                ) { onFKJump(rowIdx, captured) })
            }
        }
        if let onDeleteRow {
            items.append(DataGridView.MenuItem(title: "Delete Row…", isDestructive: true) {
                selectedRowIndex = rowIdx
                onRowSelected?(rowIdx)
                onDeleteRow(rowIdx)
            })
        }
        return items
    }

    private func handleCellDoubleClick(row: Int, col: Int) {
        guard isEditable, row < result.rows.count, col < result.rows[row].count else { return }
        // All edits route through the field-editor sheet: cells don't capture
        // mouse input (so first-click selection works), so they can't host an
        // inline TextField anyway.
        fieldEditorCell = (row: row, col: col)
    }

    @ViewBuilder
    private func cellView(rowIdx: Int, colIdx: Int) -> some View {
        // Guard against stale row/column IDs that the table may request
        // after the result changes (e.g., when switching tabs).
        if rowIdx < result.rows.count, colIdx < result.rows[rowIdx].count, colIdx < columnMeta.count {
            let cell = result.rows[rowIdx][colIdx]
            let meta = columnMeta[colIdx]
            let kind = meta.editorKind.resolved(forValue: cell.isNull ? "" : cell.displayString)
            let renderKind = CellRenderKind.from(column: meta.info, cell: cell)
            let fkInfo = meta.foreignKey
            HStack(spacing: 4) {
                if renderKind.alignment == .trailing { Spacer(minLength: 0) }
                CellTypeBadge(kind: kind)
                cellContentView(cell: cell, renderKind: renderKind)
                if renderKind.alignment == .leading { Spacer(minLength: 0) }
                // FK affordance. The hosting cell returns nil from hitTest so
                // SwiftUI gestures can't fire here — the icon is visual only.
                // Activation routes through Cmd-click or the context menu.
                if let fkInfo, !cell.isNull, fkInfo.referencedTable != nil {
                    Image(systemName: "arrow.up.right.square")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("Foreign key → \(fkInfo.referencedTable ?? ""). Cmd-click or right-click to follow.")
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: renderKind.alignment == .trailing ? .trailing : .leading)
        } else {
            Text("")
        }
    }

    /// Renders the cell's text using a typography appropriate to its category:
    /// dim for NULL, monospaced for values, and a dot indicator for booleans.
    @ViewBuilder
    private func cellContentView(cell: CellValue, renderKind: CellRenderKind) -> some View {
        switch renderKind {
        case .null:
            // ‹NULL› with angle brackets distinguishes the meta-value from a
            // literal text cell whose contents happen to be "NULL".
            Text("‹NULL›")
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.tertiary)
        case .boolean:
            let isTrue = cell.displayString == "true"
            HStack(spacing: 5) {
                Circle()
                    .fill(isTrue ? Color.green : Color.gray.opacity(0.45))
                    .frame(width: 7, height: 7)
                Text(isTrue ? "true" : "false")
                    .font(.system(.body, design: .monospaced))
            }
        case .uuid:
            Text(cell.displayString)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        case .binary:
            Text(cell.displayString)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        case .number, .network, .date, .timestamp, .json, .text:
            Text(cell.displayString)
                .font(.system(.body, design: .monospaced))
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func fieldEditorSheet(rowIdx: Int, colIdx: Int, cell: CellValue) -> some View {
        let meta = colIdx < columnMeta.count ? columnMeta[colIdx] : nil
        let colName = meta?.name ?? "Column"
        let info = meta?.info
        FieldEditorView(
            columnName: colName,
            dataType: info?.dataType ?? "text",
            isNullable: info?.isNullable ?? true,
            initialValue: cell,
            onSave: { newText in
                fieldEditorCell = nil
                onCellEdited?(rowIdx, colIdx, newText)
            },
            onCancel: {
                fieldEditorCell = nil
            }
        )
    }
}

// MARK: - Cell Render Classification

/// Classifies a cell for *display* (alignment, typography, color), as opposed
/// to `FieldEditorKind`, which classifies it for choosing an *editor* widget.
enum CellRenderKind {
    case null, boolean, number, uuid, date, timestamp, json, binary, network, text

    /// Numeric values right-align so digit columns line up by magnitude. All
    /// other categories left-align for natural reading order.
    var alignment: HorizontalAlignment {
        self == .number ? .trailing : .leading
    }

    static func from(column: ColumnInfo?, cell: CellValue) -> CellRenderKind {
        if cell.isNull { return .null }
        guard let info = column else { return .text }
        let dt = info.dataType.lowercased().trimmingCharacters(in: .whitespaces)
        let udt = info.udtName?.lowercased() ?? ""
        switch dt {
        case "boolean", "bool": return .boolean
        case "uuid": return .uuid
        case "date": return .date
        case "json", "jsonb": return .json
        case "bytea": return .binary
        case "inet", "cidr", "macaddr", "macaddr8": return .network
        default: break
        }
        if dt.contains("timestamp") || dt.hasPrefix("time ") || dt == "time" { return .timestamp }
        let numerics: Set<String> = [
            "smallint", "integer", "bigint", "decimal", "numeric",
            "real", "double precision", "smallserial", "serial", "bigserial", "money",
        ]
        let udtNumerics: Set<String> = ["int2", "int4", "int8", "float4", "float8", "numeric"]
        if numerics.contains(dt) || udtNumerics.contains(udt) { return .number }
        return .text
    }
}

extension ColumnInfo {
    /// Returns the compact form of a PostgreSQL type name used in column
    /// headers (e.g. "integer" → "int4", "character varying" → "varchar",
    /// "timestamp without time zone" → "timestamp"). Prefers the catalog-level
    /// `udtName` when it's already short, otherwise falls back to a curated
    /// map of long names; returns the original on no match.
    static func shortTypeName(dataType: String, udtName: String?) -> String {
        let dt = dataType.lowercased().trimmingCharacters(in: .whitespaces)
        let udt = udtName?.lowercased() ?? ""
        if !udt.isEmpty, udt != dt {
            let aliases: [String: String] = [
                "int2": "int2", "int4": "int4", "int8": "int8",
                "float4": "float4", "float8": "float8",
                "bpchar": "char", "varchar": "varchar",
                "timestamptz": "timestamptz", "timetz": "timetz",
            ]
            if let mapped = aliases[udt] { return mapped }
        }
        let longMap: [String: String] = [
            "smallint": "int2",
            "integer": "int4",
            "bigint": "int8",
            "real": "float4",
            "double precision": "float8",
            "character varying": "varchar",
            "character": "char",
            "timestamp without time zone": "timestamp",
            "timestamp with time zone": "timestamptz",
            "time without time zone": "time",
            "time with time zone": "timetz",
            "boolean": "bool",
        ]
        return longMap[dt] ?? dt
    }
}

// MARK: - DataGridView (AppKit-backed)

/// Native AppKit data grid wrapping NSScrollView + NSTableView. Replaces
/// SwiftUI's `Table` so we get reliable first-click row selection, hardware-
/// accelerated scrolling on large result sets, and native vertical column
/// dividers via `gridStyleMask` that always line up with the header.
///
/// Cells are still SwiftUI views — each NSTableCellView hosts an
/// `NSHostingView` whose root view is the SwiftUI cell content. That keeps
/// the type-aware rendering, badges, NULL styling, etc., while delegating
/// the heavy lifting (scrolling, selection, sort, drag-resize) to AppKit.
struct DataGridView: NSViewRepresentable {
    struct Column {
        let id: Int
        let title: String
        let rawName: String
        let minWidth: CGFloat
    }

    struct MenuItem {
        let title: String
        let isDestructive: Bool
        let action: () -> Void
    }

    /// Set on the NSTableView so UI tests can find the grid.
    var accessibilityIdentifier: String?
    let rowCount: Int
    /// Stable identity of the underlying result. Bumped whenever rows change
    /// (new query, inline cell edit, etc.). The Coordinator uses this to skip
    /// the expensive `reloadData()` pass when only selection or unrelated
    /// SwiftUI inputs changed.
    let resultRevision: UUID
    let columns: [Column]
    @Binding var selectedRowIndex: Int?
    var pendingDeleteRow: Int? = nil
    var sortColumnName: String?
    var sortAscending: Bool
    var onSelectionChanged: (Int?) -> Void
    var onColumnHeaderClicked: (String) -> Void
    var onDoubleClick: (Int, Int) -> Void
    var onDeleteSelected: () -> Void
    var onCopyRows: (IndexSet) -> Void
    var contextMenuItems: (Int, IndexSet) -> [MenuItem]
    var renderCell: (Int, Int) -> AnyView
    /// Cmd-click handler. Returns true to consume the event (suppressing the
    /// default multi-select toggle), false to fall through to normal handling.
    var onCmdClick: ((Int, Int) -> Bool)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true

        let tableView = FocusableTableView()
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.gridStyleMask = [.solidVerticalGridLineMask]
        tableView.gridColor = NSColor.separatorColor
        tableView.style = .fullWidth
        tableView.allowsEmptySelection = true
        // Multi-selection enabled — Shift-click extends to a contiguous range,
        // Cmd-click toggles individual rows in/out of the selection.
        tableView.allowsMultipleSelection = true
        tableView.allowsColumnSelection = false
        tableView.allowsColumnReordering = false
        tableView.allowsColumnResizing = true
        tableView.usesAutomaticRowHeights = false
        tableView.rowHeight = 22
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.dataSource = context.coordinator
        tableView.delegate = context.coordinator
        tableView.target = context.coordinator
        tableView.doubleAction = #selector(Coordinator.handleDoubleClick(_:))
        tableView.menu = NSMenu()
        tableView.menu?.delegate = context.coordinator
        tableView.headerView?.menu = nil

        // Initial column install. We rebuild on column-shape changes in update().
        for col in columns {
            tableView.addTableColumn(makeColumn(for: col))
        }

        if let accessibilityIdentifier {
            tableView.setAccessibilityIdentifier(accessibilityIdentifier)
        }
        scrollView.documentView = tableView
        context.coordinator.tableView = tableView

        let coordinator = context.coordinator
        tableView.onCmdClick = { [weak coordinator] row, col in
            coordinator?.parent.onCmdClick?(row, col) ?? false
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let tableView = scrollView.documentView as? FocusableTableView else { return }
        let coordinator = context.coordinator
        coordinator.parent = self

        // Rebuild columns only if the column set actually changed — column
        // identity is the column index in the result.
        let currentIDs = tableView.tableColumns.compactMap { Int($0.identifier.rawValue) }
        let desiredIDs = columns.map(\.id)
        let columnsChanged = currentIDs != desiredIDs ||
            zip(tableView.tableColumns, columns).contains { $0.0.title != $0.1.title }

        if columnsChanged {
            for c in tableView.tableColumns { tableView.removeTableColumn(c) }
            for col in columns { tableView.addTableColumn(makeColumn(for: col)) }
        }

        // SwiftUI calls updateNSView whenever any observed property the parent
        // reads changes — selection, loading flags, filter SQL, etc. Reloading
        // every cell on every one of those was the dominant cost of the grid.
        // Skip reloadData when neither the columns nor the underlying result
        // revision changed; selection/sort sync below still runs.
        let dataChanged = columnsChanged
            || coordinator.lastReloadRowCount != rowCount
            || coordinator.lastReloadResultRevision != resultRevision
            || coordinator.lastReloadSortKey != (sortColumnName ?? "")
            || coordinator.lastReloadSortAscending != sortAscending
        if dataChanged {
            tableView.reloadData()
            coordinator.lastReloadRowCount = rowCount
            coordinator.lastReloadResultRevision = resultRevision
            coordinator.lastReloadSortKey = sortColumnName ?? ""
            coordinator.lastReloadSortAscending = sortAscending
        }

        // Sync selection from the binding into the table. The flag suppresses
        // the resulting tableViewSelectionDidChange callback so we don't write
        // back into the SwiftUI binding during a view update.
        let target = pendingDeleteRow ?? selectedRowIndex
        let desiredSelection = target.flatMap { (0 ..< rowCount).contains($0) ? IndexSet(integer: $0) : nil } ?? IndexSet()
        // The inspector tracks one active row. Keep the rest of AppKit's
        // selection on a binding echo, but reset it when the result changes.
        let activeRow = tableView.selectedRow >= 0 ? tableView.selectedRow : nil
        let singleRowOnly = dataChanged || pendingDeleteRow != nil
        if activeRow != desiredSelection.first || (singleRowOnly && tableView.selectedRowIndexes != desiredSelection) {
            coordinator.isSyncingFromSwiftUI = true
            tableView.selectRowIndexes(desiredSelection, byExtendingSelection: false)
            coordinator.isSyncingFromSwiftUI = false
        }

        // Sort indicator on the header. Cheap to refresh unconditionally — it
        // touches a handful of NSTableColumn objects, not the row body.
        if columnsChanged || dataChanged {
            for col in tableView.tableColumns {
                tableView.setIndicatorImage(nil, in: col)
            }
            if let name = sortColumnName,
               let col = tableView.tableColumns.first(where: {
                   coordinator.rawName(forColumnId: Int($0.identifier.rawValue) ?? -1) == name
               })
            {
                let indicator = NSImage(named: sortAscending ? "NSAscendingSortIndicator" : "NSDescendingSortIndicator")
                tableView.setIndicatorImage(indicator, in: col)
                tableView.highlightedTableColumn = col
            }
        }
    }

    private func makeColumn(for col: Column) -> NSTableColumn {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(rawValue: String(col.id)))
        column.title = col.title
        column.minWidth = col.minWidth
        column.width = max(col.minWidth, 140)
        column.resizingMask = .userResizingMask
        // Sort descriptor key uses the raw column name so we can map it back
        // to the caller's sort callback (which expects the SQL column name).
        column.sortDescriptorPrototype = NSSortDescriptor(key: col.rawName, ascending: true)
        return column
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: DataGridView
        weak var tableView: NSTableView?
        private let cellIdentifier = NSUserInterfaceItemIdentifier(rawValue: "DataGridCell")
        // Set true while updateNSView is syncing SwiftUI → NSTableView so the
        // resulting tableViewSelectionDidChange notification doesn't bounce
        // back through the binding mid-view-update.
        var isSyncingFromSwiftUI = false

        // Last-reload signature. updateNSView compares against the new values
        // and only invokes `reloadData()` when the *data* actually changed —
        // selection/binding-only edits skip the expensive cell rebuild.
        var lastReloadRowCount: Int = -1
        var lastReloadResultRevision: UUID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        var lastReloadSortKey: String = ""
        var lastReloadSortAscending: Bool = true

        init(_ parent: DataGridView) {
            self.parent = parent
        }

        func rawName(forColumnId id: Int) -> String? {
            parent.columns.first(where: { $0.id == id })?.rawName
        }

        // MARK: NSTableViewDataSource

        func numberOfRows(in tableView: NSTableView) -> Int {
            parent.rowCount
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let key = tableView.sortDescriptors.first?.key else { return }
            parent.onColumnHeaderClicked(key)
        }

        // MARK: NSTableViewDelegate

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn,
                  let colId = Int(tableColumn.identifier.rawValue),
                  row >= 0, row < parent.rowCount
            else { return nil }

            // We always recreate the hosting view's root view — SwiftUI cell
            // content is cheap and this is the simplest path to "always
            // reflects the latest model state".
            let view = parent.renderCell(row, colId)

            if let cellView = tableView.makeView(withIdentifier: cellIdentifier, owner: self) as? HostingCellView {
                cellView.update(rootView: view)
                return cellView
            }
            let cellView = HostingCellView(rootView: view)
            cellView.identifier = cellIdentifier
            return cellView
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            // Skip the bounce when the change came from updateNSView pushing
            // the SwiftUI binding into the table.
            if isSyncingFromSwiftUI { return }
            guard let tv = notification.object as? NSTableView else { return }
            // The inspector and single-row actions use the active row.
            let newIdx: Int? = tv.selectedRow >= 0 ? tv.selectedRow : nil
            if parent.selectedRowIndex != newIdx {
                parent.selectedRowIndex = newIdx
                parent.onSelectionChanged(newIdx)
            }
        }

        @objc func handleDoubleClick(_ sender: Any?) {
            guard let tv = tableView else { return }
            let row = tv.clickedRow
            let col = tv.clickedColumn
            guard row >= 0, col >= 0,
                  let colId = Int(tv.tableColumns[col].identifier.rawValue) else { return }
            parent.onDoubleClick(row, colId)
        }

        // MARK: Context menu

        static func copySelection(clicked: Int, selected: IndexSet) -> IndexSet {
            selected.contains(clicked) ? selected : IndexSet(integer: clicked)
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let tv = tableView else { return }
            // Right-click semantics: the row under the cursor is the operand
            // even if it isn't selected. Mirror Finder-style behavior.
            let targetRow = tv.clickedRow >= 0 ? tv.clickedRow : tv.selectedRow
            guard targetRow >= 0 else { return }

            let selection = Self.copySelection(clicked: targetRow, selected: tv.selectedRowIndexes)
            for item in parent.contextMenuItems(targetRow, selection) {
                let menuItem = NSMenuItem(title: item.title, action: #selector(menuItemClicked(_:)), keyEquivalent: "")
                menuItem.target = self
                menuItem.representedObject = item.action
                if item.isDestructive {
                    menuItem.attributedTitle = NSAttributedString(
                        string: item.title, attributes: [.foregroundColor: NSColor.systemRed]
                    )
                }
                menu.addItem(menuItem)
            }
        }

        @objc private func menuItemClicked(_ sender: NSMenuItem) {
            (sender.representedObject as? () -> Void)?()
        }
    }

    // MARK: - HostingCellView

    /// NSTableCellView that hosts a SwiftUI view edge-to-edge. Reused across
    /// scrolling via NSTableView's normal recycling.
    ///
    /// Hit-testing returns nil so mouse events bypass the SwiftUI subtree and
    /// reach the underlying NSTableView — that's what makes single-click row
    /// selection work on the *first* click. SwiftUI cells are display-only;
    /// in-place editing happens via the field-editor sheet.
    private final class HostingCellView: NSTableCellView {
        private var hosting: NSHostingView<AnyView>

        init(rootView: AnyView) {
            hosting = NSHostingView(rootView: rootView)
            super.init(frame: .zero)
            hosting.translatesAutoresizingMaskIntoConstraints = false
            addSubview(hosting)
            NSLayoutConstraint.activate([
                hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
                hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
                hosting.topAnchor.constraint(equalTo: topAnchor),
                hosting.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used") }

        func update(rootView: AnyView) {
            hosting.rootView = rootView
        }

        // Catch the click at the cell level — if we let it fall through to
        // the inner NSHostingView, SwiftUI's gesture machinery absorbs the
        // mouseDown without doing anything useful, and the table never gets
        // a chance to select.
        override func hitTest(_ point: NSPoint) -> NSView? {
            frame.contains(point) ? self : nil
        }

        // Required so the first click on the table — even when the table
        // isn't yet first responder — registers as a real selection click
        // rather than getting consumed by window activation.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        // Forward the mouseDown up to the host NSTableView so its built-in
        // selection logic runs. Walking via superview chain (rather than
        // nextResponder) is more reliable here because NSTableRowView's
        // default mouseDown silently consumes the event.
        override func mouseDown(with event: NSEvent) {
            var view: NSView? = superview
            while let v = view {
                if let table = v as? NSTableView {
                    table.mouseDown(with: event)
                    return
                }
                view = v.superview
            }
        }
    }

    // MARK: - FocusableTableView

    /// NSTableView subclass that accepts the first mouse click as a real
    /// click — both becomes-first-responder AND selects the row in one
    /// gesture.
    final class FocusableTableView: NSTableView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var acceptsFirstResponder: Bool { true }

        /// Optional Cmd-click sink. Returns true to consume the click; false
        /// (or nil) lets NSTableView run its default Cmd-click multi-select.
        var onCmdClick: ((Int, Int) -> Bool)?

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.command), let onCmdClick {
                let point = convert(event.locationInWindow, from: nil)
                let r = row(at: point)
                let c = column(at: point)
                if r >= 0, c >= 0, c < tableColumns.count,
                   let colId = Int(tableColumns[c].identifier.rawValue),
                   onCmdClick(r, colId)
                {
                    return
                }
            }
            window?.makeFirstResponder(self)
            super.mouseDown(with: event)
        }

        override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
            if item.action == #selector(copy(_:)) { return selectedRow >= 0 }
            return super.validateUserInterfaceItem(item)
        }

        @objc func copy(_ sender: Any?) {
            guard let coordinator = delegate as? Coordinator else { return }
            coordinator.parent.onCopyRows(selectedRowIndexes)
        }

        // Forward delete / backspace to the bound delete callback when a
        // row is selected, matching SwiftUI Table's onDeleteCommand behavior.
        override func keyDown(with event: NSEvent) {
            let chars = event.charactersIgnoringModifiers ?? ""
            if chars == "\u{7F}" || chars == "\u{8}", selectedRow >= 0 {
                if let coord = delegate as? Coordinator {
                    coord.parent.onDeleteSelected()
                    return
                }
            }
            super.keyDown(with: event)
        }
    }
}
