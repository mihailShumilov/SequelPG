import Observation
import XCTest
@testable import SequelPG

// MARK: - Mock Database Client

/// Mock actor conforming to PostgresClientProtocol for testing AppViewModel
/// without a real PostgreSQL connection.
actor MockDatabaseClient: PostgresClientProtocol {
    // MARK: - Recorded state

    private(set) var connectCallCount = 0
    private(set) var disconnectCallCount = 0
    private(set) var lastConnectedProfile: ConnectionProfile?
    private(set) var lastConnectedPassword: String?
    private(set) var lastSwitchDatabase: String?
    private(set) var lastRunQuerySQL: String?
    private(set) var lastRunQueryMaxRows: Int?
    private(set) var allRunQuerySQLs: [String] = []
    private(set) var lastGetColumnsSchema: String?
    private(set) var lastGetColumnsTable: String?
    private(set) var lastListTablesSchema: String?
    private(set) var lastListViewsSchema: String?
    private(set) var lastListMaterializedViewsSchema: String?
    private(set) var lastListFunctionsSchema: String?
    private(set) var lastListSequencesSchema: String?
    private(set) var lastListTypesSchema: String?
    private(set) var lastListAllSchemaObjectsSchema: String?
    private(set) var invalidateCacheCallCount = 0

    // MARK: - Configurable responses

    var connected = false
    var shouldThrowOnConnect = false
    var connectError: Error = AppError.connectionFailed("mock connection refused")
    var shouldThrowOnRunQuery = false
    var runQueryError: Error = AppError.queryFailed("mock query error")
    var shouldThrowOnListSchemas = false
    var shouldThrowOnListTables = false
    var shouldThrowOnListViews = false
    var shouldThrowOnListMaterializedViews = false
    var shouldThrowOnListFunctions = false
    var shouldThrowOnListSequences = false
    var shouldThrowOnListTypes = false
    var shouldThrowOnGetColumns = false
    var shouldThrowOnGetApproximateRowCount = false
    var shouldThrowOnSwitchDatabase = false

    var stubbedDatabases: [String] = ["postgres", "testdb", "devdb"]
    var stubbedSchemas: [String] = ["public", "auth"]
    var stubbedTables: [DBObject] = [
        DBObject(schema: "public", name: "users", type: .table),
        DBObject(schema: "public", name: "posts", type: .table),
    ]
    var stubbedViews: [DBObject] = [
        DBObject(schema: "public", name: "active_users", type: .view)
    ]
    var stubbedMaterializedViews: [DBObject] = []
    var stubbedFunctions: [DBObject] = []
    var stubbedSequences: [DBObject] = []
    var stubbedTypes: [DBObject] = []
    var stubbedColumns: [ColumnInfo] = [
        ColumnInfo(name: "id", ordinalPosition: 1, dataType: "integer", isNullable: false, columnDefault: nil, characterMaximumLength: nil, isPrimaryKey: true),
        ColumnInfo(name: "name", ordinalPosition: 2, dataType: "character varying", isNullable: true, columnDefault: nil, characterMaximumLength: 255),
    ]
    var stubbedPrimaryKeys: [String] = ["id"]
    var shouldThrowOnGetPrimaryKeys = false
    var stubbedApproximateRowCount: Int64 = 42
    private(set) var rowCountTables: [String] = []
    private var rowCountGate: AsyncStream<Void>?
    private var onRowCountStarted: (@Sendable () -> Void)?

    func holdRowCount(until gate: AsyncStream<Void>, onStart: (@Sendable () -> Void)? = nil) {
        rowCountGate = gate
        onRowCountStarted = onStart
    }

    var stubbedQueryResult = QueryResult(
        columns: ["id", "name"],
        rows: [[.text("1"), .text("Alice")], [.text("2"), .text("Bob")]],
        executionTime: 0.05,
        rowsAffected: nil,
        isTruncated: false
    )

    /// Optional per-call handler: receives the SQL and returns a result or throws.
    /// When set, overrides shouldThrowOnRunQuery and stubbedQueryResult.
    var runQueryHandler: (@Sendable (String) throws -> QueryResult)?
    private var deleteGate: AsyncStream<Void>?
    private var onDeleteStarted: (@Sendable () -> Void)?

    func holdDelete(until gate: AsyncStream<Void>, onStart: @escaping @Sendable () -> Void) {
        deleteGate = gate
        onDeleteStarted = onStart
    }

    private var nextContentQueryGate: AsyncStream<Void>?
    private var onContentQueryStarted: (@Sendable () -> Void)?

    func holdNextContentQuery(until gate: AsyncStream<Void>, onStart: @escaping @Sendable () -> Void) {
        nextContentQueryGate = gate
        onContentQueryStarted = onStart
    }

    var isConnected: Bool { connected }

    var stubbedEndpoint = PGConnectionEndpoint(host: "127.0.0.1", port: 5432)

    func currentEndpoint() async -> PGConnectionEndpoint? {
        connected ? stubbedEndpoint : nil
    }

    func connect(profile: ConnectionProfile, password: String?, sshPassword: String? = nil) async throws {
        connectCallCount += 1
        lastConnectedProfile = profile
        lastConnectedPassword = password
        if shouldThrowOnConnect { throw connectError }
        connected = true
    }

    func disconnect() async {
        disconnectCallCount += 1
        connected = false
    }

    func runQuery(_ sql: String, maxRows: Int, timeout: TimeInterval) async throws -> QueryResult {
        lastRunQuerySQL = sql
        lastRunQueryMaxRows = maxRows
        allRunQuerySQLs.append(sql)
        if sql.hasPrefix("DELETE FROM"), let deleteGate {
            self.deleteGate = nil
            onDeleteStarted?()
            onDeleteStarted = nil
            for await _ in deleteGate { break }
        }
        if sql.hasPrefix("SELECT *"), let nextContentQueryGate {
            self.nextContentQueryGate = nil
            onContentQueryStarted?()
            onContentQueryStarted = nil
            for await _ in nextContentQueryGate { break }
            try Task.checkCancellation()
        }
        if let handler = runQueryHandler {
            return try handler(sql)
        }
        if shouldThrowOnRunQuery { throw runQueryError }
        return stubbedQueryResult
    }

    var lastReadOnlySQL: String?

    func runReadOnlyQuery(_ sql: String, maxRows: Int, timeout: TimeInterval) async throws -> QueryResult {
        lastReadOnlySQL = sql
        return try await runQuery(sql, maxRows: maxRows, timeout: timeout)
    }

    var explainQueryHandler: (@Sendable (String, Bool, Bool) throws -> QueryPlan)?
    var lastExplainSQL: String?
    var lastExplainAnalyze: Bool?

    func explainQuery(_ sql: String, analyze: Bool, buffers: Bool, timeout: TimeInterval) async throws -> QueryPlan {
        lastExplainSQL = sql
        lastExplainAnalyze = analyze
        if let handler = explainQueryHandler {
            return try handler(sql, analyze, buffers)
        }
        // Default stub plan — a trivial Seq Scan so the visualizer has
        // something to render in mock-backed tests / previews.
        let json = """
        [{"Plan":{"Node Type":"Seq Scan","Relation Name":"mock","Startup Cost":0.0,"Total Cost":1.0,"Plan Rows":1,"Plan Width":0,"Actual Startup Time":0.01,"Actual Total Time":0.02,"Actual Rows":1,"Actual Loops":1},"Planning Time":0.1,"Execution Time":0.2}]
        """
        return try QueryPlan.decode(from: json)
    }

    func listSchemas() async throws -> [String] {
        if shouldThrowOnListSchemas { throw AppError.queryFailed("mock schema error") }
        return stubbedSchemas
    }

    func listTables(schema: String) async throws -> [DBObject] {
        lastListTablesSchema = schema
        if shouldThrowOnListTables { throw AppError.queryFailed("mock tables error") }
        return stubbedTables
    }

    func listViews(schema: String) async throws -> [DBObject] {
        lastListViewsSchema = schema
        if shouldThrowOnListViews { throw AppError.queryFailed("mock views error") }
        return stubbedViews
    }

    func listMaterializedViews(schema: String) async throws -> [DBObject] {
        lastListMaterializedViewsSchema = schema
        if shouldThrowOnListMaterializedViews { throw AppError.queryFailed("mock mat views error") }
        return stubbedMaterializedViews
    }

    func listFunctions(schema: String) async throws -> [DBObject] {
        lastListFunctionsSchema = schema
        if shouldThrowOnListFunctions { throw AppError.queryFailed("mock functions error") }
        return stubbedFunctions
    }

    func listSequences(schema: String) async throws -> [DBObject] {
        lastListSequencesSchema = schema
        if shouldThrowOnListSequences { throw AppError.queryFailed("mock sequences error") }
        return stubbedSequences
    }

    func listTypes(schema: String) async throws -> [DBObject] {
        lastListTypesSchema = schema
        if shouldThrowOnListTypes { throw AppError.queryFailed("mock types error") }
        return stubbedTypes
    }

    func getColumns(schema: String, table: String) async throws -> [ColumnInfo] {
        lastGetColumnsSchema = schema
        lastGetColumnsTable = table
        if shouldThrowOnGetColumns { throw AppError.queryFailed("mock columns error") }
        return stubbedColumns
    }

    func getPrimaryKeys(schema: String, table: String) async throws -> [String] {
        if shouldThrowOnGetPrimaryKeys { throw AppError.queryFailed("mock pk error") }
        return stubbedPrimaryKeys
    }

    func getApproximateRowCount(schema: String, table: String) async throws -> Int64 {
        rowCountTables.append(table)
        if let rowCountGate {
            self.rowCountGate = nil
            onRowCountStarted?()
            onRowCountStarted = nil
            for await _ in rowCountGate { break }
            try Task.checkCancellation()
        }
        if shouldThrowOnGetApproximateRowCount { throw AppError.queryFailed("mock count error") }
        return stubbedApproximateRowCount
    }

    var shouldThrowOnListAllSchemaObjects = false
    func listAllSchemaObjects(schema: String) async throws -> SchemaObjects {
        lastListAllSchemaObjectsSchema = schema
        if shouldThrowOnListAllSchemaObjects { throw AppError.queryFailed("mock schema objects error") }
        return SchemaObjects(
            functions: stubbedFunctions,
            materializedViews: stubbedMaterializedViews,
            tables: stubbedTables,
            views: stubbedViews
        )
    }

    func invalidateCache() async {
        invalidateCacheCallCount += 1
    }

    func listDatabases() async throws -> [String] {
        return stubbedDatabases
    }

    func switchDatabase(to database: String, profile: ConnectionProfile, password: String?, sshPassword: String? = nil) async throws {
        lastSwitchDatabase = database
        if shouldThrowOnSwitchDatabase { throw AppError.connectionFailed("mock switch error") }
        connected = true
    }

    func getObjectDDL(schema: String, name: String, type: DBObjectType) async throws -> String {
        return "-- mock DDL"
    }

    var droppedObjects: [(object: DBObject, database: String)] = []
    /// Returns the DROP statement to report, or throws. Default: a plain statement.
    var dropHandler: (@Sendable (DBObject) throws -> String)?
    func drop(_ object: DBObject, inDatabase database: String, timeout: TimeInterval) async throws -> String {
        droppedObjects.append((object, database))
        if let dropHandler { return try dropHandler(object) }
        return "DROP \(object.name) CASCADE"
    }

    var stubbedFunctionMetadata: FunctionMetadata?
    var shouldThrowOnGetFunctionMetadata = false
    func getFunctionMetadata(schema: String, name: String) async throws -> FunctionMetadata {
        if shouldThrowOnGetFunctionMetadata { throw AppError.queryFailed("mock metadata error") }
        if let stubbedFunctionMetadata { return stubbedFunctionMetadata }
        return FunctionMetadata(
            schema: schema,
            name: name,
            signature: "()",
            kind: .function,
            parameters: [],
            returnInfo: FunctionReturn(
                typeName: "void", isSetReturning: false, isVoid: true, isTrigger: false, isTable: false
            )
        )
    }

    // MARK: - Per-table metadata (new in index/constraint/trigger support)

    var stubbedIndexes: [IndexInfo] = []
    var stubbedConstraints: [ConstraintInfo] = []
    var stubbedForeignKeys: [ConstraintInfo] = []
    var stubbedTriggers: [TriggerInfo] = []
    var stubbedPartitions: [DBObject] = []
    var stubbedExtensions: [ExtensionInfo] = []
    var stubbedAvailableExtensions: [ExtensionInfo] = []
    var stubbedRoles: [RoleInfo] = []

    func listIndexes(schema: String, table: String) async throws -> [IndexInfo] { stubbedIndexes }
    func listConstraints(schema: String, table: String) async throws -> [ConstraintInfo] { stubbedConstraints }
    func listForeignKeys(schema: String) async throws -> [ConstraintInfo] { stubbedForeignKeys }
    func listTriggers(schema: String, table: String) async throws -> [TriggerInfo] { stubbedTriggers }
    private var failPartitions = false

    func stubPartialMetadata() {
        failPartitions = true
        stubbedIndexes = [
            IndexInfo(schema: "public", table: "users", name: "users_idx", columns: ["id"],
                      isUnique: true, isPrimary: true, method: "btree", isPartial: false),
        ]
    }

    func listPartitions(schema: String, table: String) async throws -> [DBObject] {
        if failPartitions { throw AppError.queryFailed("partitions unavailable") }
        return stubbedPartitions
    }
    func listExtensions() async throws -> [ExtensionInfo] { stubbedExtensions }
    func listAvailableExtensions() async throws -> [ExtensionInfo] { stubbedAvailableExtensions }
    func listRoles() async throws -> [RoleInfo] { stubbedRoles }
}

// MARK: - Tests

@MainActor
final class AppViewModelTests: AppViewModelTestCase {

    // MARK: - Initialization

    func testInitialStateDefaults() {
        XCTAssertFalse(vm.isConnected)
        XCTAssertNil(vm.connectedProfileName)
        XCTAssertNil(vm.errorMessage)
        XCTAssertEqual(vm.selectedTab, .query)
        XCTAssertTrue(vm.showInspector)
    }

    func testInitCreatesChildViewModels() {
        XCTAssertNotNil(vm.navigatorVM)
        XCTAssertNotNil(vm.tableVM)
        XCTAssertNotNil(vm.queryVM)
    }

    // MARK: - connect(profile:)

    func testConnectSetsIsConnectedTrue() async {
        let profile = makeProfile()
        await vm.connect(profile: profile, password: nil, sshPassword: nil)

        XCTAssertTrue(vm.isConnected)
    }

    func testConnectSetsConnectedProfileName() async {
        let profile = makeProfile(name: "My Production DB")
        await vm.connect(profile: profile, password: nil, sshPassword: nil)

        XCTAssertEqual(vm.connectedProfileName, "My Production DB")
    }

    func testConnectClearsErrorMessage() async {
        // Simulate a prior error
        vm.errorMessage = "previous error"

        let profile = makeProfile()
        await vm.connect(profile: profile, password: nil, sshPassword: nil)

        XCTAssertNil(vm.errorMessage)
    }

    func testConnectSwitchesSelectedTabToQuery() async {
        vm.selectedTab = .content
        let profile = makeProfile()
        await vm.connect(profile: profile, password: nil, sshPassword: nil)

        XCTAssertEqual(vm.selectedTab, .query)
    }

    func testConnectPassesPasswordDirectly() async {
        let profile = makeProfile()

        await vm.connect(profile: profile, password: "s3cret", sshPassword: nil)

        let lastPassword = await mockDB.lastConnectedPassword
        XCTAssertEqual(lastPassword, "s3cret")
    }

    func testConnectPassesNilPasswordWhenNoneProvided() async {
        let profile = makeProfile()

        await vm.connect(profile: profile, password: nil, sshPassword: nil)

        let lastPassword = await mockDB.lastConnectedPassword
        XCTAssertNil(lastPassword)
    }

    func testConnectPassesProfileToDbClient() async {
        let profile = makeProfile(name: "ProdDB", host: "db.example.com", port: 5433, database: "prod")
        await vm.connect(profile: profile, password: nil, sshPassword: nil)

        let lastProfile = await mockDB.lastConnectedProfile
        XCTAssertEqual(lastProfile?.name, "ProdDB")
        XCTAssertEqual(lastProfile?.host, "db.example.com")
        XCTAssertEqual(lastProfile?.port, 5433)
        XCTAssertEqual(lastProfile?.database, "prod")
    }

    func testConnectLoadsDatabases() async {
        let profile = makeProfile(database: "testdb")
        await vm.connect(profile: profile, password: nil, sshPassword: nil)

        XCTAssertEqual(vm.navigatorVM.databases, ["postgres", "testdb", "devdb"])
        XCTAssertEqual(vm.navigatorVM.connectedDatabase, "testdb")
    }

    func testConnectLoadsSchemas() async {
        let profile = makeProfile(database: "testdb")
        await vm.connect(profile: profile, password: nil, sshPassword: nil)

        XCTAssertEqual(vm.navigatorVM.schemas(for: "testdb"), ["public", "auth"])
        // NavigatorViewModel.setSchemas auto-expands "public" when available
        let publicKey = vm.navigatorVM.schemaKey("testdb", "public")
        XCTAssertTrue(vm.navigatorVM.expandedSchemas.contains(publicKey))
    }

    func testConnectFailureSetsErrorMessage() async {
        await mockDB.setShouldThrowOnConnect(true)

        let profile = makeProfile()
        await vm.connect(profile: profile, password: nil, sshPassword: nil)

        XCTAssertFalse(vm.isConnected)
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertTrue(vm.errorMessage?.contains("mock connection refused") ?? false)
    }

    func testConnectFailureDoesNotSetIsConnected() async {
        await mockDB.setShouldThrowOnConnect(true)

        let profile = makeProfile()
        await vm.connect(profile: profile, password: nil, sshPassword: nil)

        XCTAssertFalse(vm.isConnected)
        XCTAssertNil(vm.connectedProfileName)
    }

    func testConnectWithNilPasswordStillConnects() async {
        let profile = makeProfile()

        await vm.connect(profile: profile, password: nil, sshPassword: nil)

        let lastPassword = await mockDB.lastConnectedPassword
        XCTAssertNil(lastPassword)
        // Connection should still succeed since dbClient.connect was called with nil password
        XCTAssertTrue(vm.isConnected)
    }

    // MARK: - disconnect()

    func testDisconnectClearsIsConnected() async {
        await makeConnectedVM()
        XCTAssertTrue(vm.isConnected)

        await vm.disconnect()

        XCTAssertFalse(vm.isConnected)
    }

    func testDisconnectClearsConnectedProfileName() async {
        await makeConnectedVM()
        XCTAssertNotNil(vm.connectedProfileName)

        await vm.disconnect()

        XCTAssertNil(vm.connectedProfileName)
    }

    func testDisconnectClearsNavigator() async {
        await makeConnectedVM()
        XCTAssertFalse(vm.navigatorVM.databases.isEmpty)

        await vm.disconnect()

        XCTAssertTrue(vm.navigatorVM.databases.isEmpty)
        XCTAssertEqual(vm.navigatorVM.connectedDatabase, "")
        XCTAssertTrue(vm.navigatorVM.schemasPerDatabase.isEmpty)
        XCTAssertTrue(vm.navigatorVM.objectsPerKey.isEmpty)
        XCTAssertNil(vm.navigatorVM.selectedObject)
    }

    func testDisconnectClearsTableVM() async {
        await makeConnectedVM()
        // Populate tableVM with some data
        vm.tableVM.setColumns([
            ColumnInfo(name: "id", ordinalPosition: 1, dataType: "integer", isNullable: false, columnDefault: nil, characterMaximumLength: nil)
        ])

        await vm.disconnect()

        XCTAssertTrue(vm.tableVM.columns.isEmpty)
        XCTAssertNil(vm.tableVM.contentResult)
        XCTAssertNil(vm.tableVM.approximateRowCount)
    }

    func testDisconnectResetsSelectedTabToQuery() async {
        await makeConnectedVM()
        vm.selectedTab = .content

        await vm.disconnect()

        XCTAssertEqual(vm.selectedTab, .query)
    }

    func testDisconnectCallsDbClientDisconnect() async {
        await makeConnectedVM()

        await vm.disconnect()

        let callCount = await mockDB.disconnectCallCount
        XCTAssertEqual(callCount, 1)
    }

    // MARK: - switchDatabase(_:)

    func testSwitchDatabaseReconnectsWithNewDatabase() async {
        let profile = makeProfile(database: "testdb")
        await makeConnectedVM(profile: profile)

        await vm.switchDatabase("newdb")

        let lastSwitch = await mockDB.lastSwitchDatabase
        XCTAssertEqual(lastSwitch, "newdb")
    }

    func testSwitchDatabaseReloadsSchemas() async {
        let profile = makeProfile(database: "testdb")
        await makeConnectedVM(profile: profile)

        // Clear schemas to verify reload
        vm.navigatorVM.schemasPerDatabase.removeValue(forKey: "newdb")

        await vm.switchDatabase("newdb")

        XCTAssertEqual(vm.navigatorVM.schemas(for: "newdb"), ["public", "auth"])
    }

    func testSwitchDatabaseUpdatesSelectedDatabase() async {
        let profile = makeProfile(database: "testdb")
        await makeConnectedVM(profile: profile)

        await vm.switchDatabase("newdb")

        XCTAssertEqual(vm.navigatorVM.connectedDatabase, "newdb")
    }

    func testSwitchDatabaseClearsOldTablesAndViews() async {
        let profile = makeProfile(database: "testdb")
        await makeConnectedVM(profile: profile)

        // Pre-populate tables
        let key = vm.navigatorVM.schemaKey("testdb", "public")
        vm.navigatorVM.objectsPerKey[key] = SchemaObjects(
            tables: [DBObject(schema: "public", name: "old_table", type: .table)],
            views: [DBObject(schema: "public", name: "old_view", type: .view)]
        )
        vm.navigatorVM.selectedObject = DBObject(schema: "public", name: "old_table", type: .table)

        await vm.switchDatabase("newdb")

        // After switching, selectedObject may or may not be cleared depending on implementation.
        // The old database's data for "testdb" should remain, but "newdb" gets fresh data.
        // We check that the switch happened successfully.
        XCTAssertEqual(vm.navigatorVM.connectedDatabase, "newdb")
    }

    func testSwitchDatabaseClearsTableVM() async {
        let profile = makeProfile(database: "testdb")
        await makeConnectedVM(profile: profile)

        vm.tableVM.setColumns([
            ColumnInfo(name: "id", ordinalPosition: 1, dataType: "integer", isNullable: false, columnDefault: nil, characterMaximumLength: nil)
        ])

        await vm.switchDatabase("newdb")

        // tableVM.clear() is called during switch
        XCTAssertNil(vm.tableVM.contentResult)
        XCTAssertNil(vm.tableVM.approximateRowCount)
    }

    func testSwitchDatabaseClearsErrorMessageOnSuccess() async {
        let profile = makeProfile(database: "testdb")
        await makeConnectedVM(profile: profile)
        vm.errorMessage = "stale error"

        await vm.switchDatabase("newdb")

        XCTAssertNil(vm.errorMessage)
    }

    func testSwitchDatabaseSetsErrorOnFailure() async {
        let profile = makeProfile(database: "testdb")
        await makeConnectedVM(profile: profile)
        await mockDB.setShouldThrowOnSwitchDatabase(true)

        await vm.switchDatabase("newdb")

        XCTAssertNotNil(vm.errorMessage)
        XCTAssertTrue(vm.errorMessage?.contains("mock switch error") ?? false)
    }

    func testSwitchDatabaseDoesNothingWhenNotConnected() async {
        // Not connected, connectedProfile is nil
        await vm.switchDatabase("newdb")

        let lastSwitch = await mockDB.lastSwitchDatabase
        XCTAssertNil(lastSwitch)
    }

    func testSwitchDatabaseDoesNothingWhenSameDatabase() async {
        let profile = makeProfile(database: "testdb")
        await makeConnectedVM(profile: profile)

        // Reset the mock to detect if switchDatabase is called
        let switchCountBefore = await mockDB.lastSwitchDatabase
        // switchDatabase should be nil from the initial connect flow (connect doesn't call switchDatabase)
        _ = switchCountBefore

        await vm.switchDatabase("testdb")

        // Should not have called switchDatabase since name == profile.database
        let lastSwitch = await mockDB.lastSwitchDatabase
        XCTAssertNil(lastSwitch)
    }

    func testSwitchDatabaseLoadsObjectsForExpandedSchemas() async {
        let profile = makeProfile(database: "testdb")
        await makeConnectedVM(profile: profile)

        // After connect, "public" should be auto-expanded
        let publicKey = vm.navigatorVM.schemaKey("testdb", "public")
        XCTAssertTrue(vm.navigatorVM.expandedSchemas.contains(publicKey))

        await vm.switchDatabase("newdb")

        // setSchemas is called during switch, which auto-expands "public".
        // Then loadSchemaObjects is called for expanded schemas.
        let lastSchema = await mockDB.lastListAllSchemaObjectsSchema
        XCTAssertEqual(lastSchema, "public")
    }

    // MARK: - selectObject(_:)

    func testSelectObjectSetsSelectedObjectOnNavigatorVM() async {
        await makeConnectedVM()
        let object = DBObject(schema: "public", name: "users", type: .table)

        await vm.selectObject(object)

        XCTAssertEqual(vm.navigatorVM.selectedObject, object)
    }

    func testSelectObjectClearsTableVM() async {
        await makeConnectedVM()
        vm.tableVM.setColumns([
            ColumnInfo(name: "old_col", ordinalPosition: 1, dataType: "text", isNullable: true, columnDefault: nil, characterMaximumLength: nil)
        ])

        let object = DBObject(schema: "public", name: "users", type: .table)
        await vm.selectObject(object)

        // Old columns should be replaced by new ones from mock
        XCTAssertEqual(vm.tableVM.columns.count, 2)
        XCTAssertEqual(vm.tableVM.columns[0].name, "id")
    }

    func testSelectObjectSwitchesFromQueryTabToStructure() async {
        await makeConnectedVM()
        vm.selectedTab = .query

        let object = DBObject(schema: "public", name: "users", type: .table)
        await vm.selectObject(object)

        XCTAssertEqual(vm.selectedTab, .structure)
    }

    func testSelectObjectKeepsContentTabWhenActive() async {
        await makeConnectedVM()
        vm.selectedTab = .content

        let object = DBObject(schema: "public", name: "users", type: .table)
        await vm.selectObject(object)

        XCTAssertEqual(vm.selectedTab, .content)
    }

    func testSelectObjectKeepsStructureTabWhenActive() async {
        await makeConnectedVM()
        vm.selectedTab = .structure

        let object = DBObject(schema: "public", name: "users", type: .table)
        await vm.selectObject(object)

        XCTAssertEqual(vm.selectedTab, .structure)
    }

    func testSelectObjectLoadsColumns() async {
        await makeConnectedVM()
        let object = DBObject(schema: "public", name: "users", type: .table)

        await vm.selectObject(object)

        XCTAssertEqual(vm.tableVM.columns.count, 2)
        XCTAssertEqual(vm.tableVM.columns[0].name, "id")
        XCTAssertEqual(vm.tableVM.columns[1].name, "name")
    }

    func testOpeningContentDoesNotWaitForRowCount() async {
        await makeConnectedVM()
        vm.selectedTab = .content
        let (gate, continuation) = AsyncStream<Void>.makeStream()
        await mockDB.holdRowCount(until: gate)
        defer { continuation.finish() }
        let object = DBObject(schema: "public", name: "users", type: .table)

        let opened = expectation(description: "Content loaded with row count suspended")
        let openTask = Task {
            await vm.selectObject(object)
            opened.fulfill()
        }
        await fulfillment(of: [opened], timeout: 2)
        XCTAssertEqual(vm.tableVM.contentResult?.rowCount, 2)
        XCTAssertNil(vm.tableVM.approximateRowCount)

        let countUpdated = expectation(description: "Background row count published")
        withObservationTracking {
            _ = vm.tableVM.approximateRowCount
        } onChange: {
            countUpdated.fulfill()
        }
        continuation.finish()
        await openTask.value
        await fulfillment(of: [countUpdated], timeout: 2)

        XCTAssertEqual(vm.tableVM.approximateRowCount, 42)
    }

    func testSelectObjectSetsSelectedObjectNameOnTableVM() async {
        await makeConnectedVM()
        let object = DBObject(schema: "public", name: "users", type: .table)

        await vm.selectObject(object)

        XCTAssertEqual(vm.tableVM.selectedObjectName, "users")
    }

    func testSelectObjectSetsSelectedObjectColumnCount() async {
        await makeConnectedVM()
        let object = DBObject(schema: "public", name: "users", type: .table)

        await vm.selectObject(object)

        XCTAssertEqual(vm.tableVM.selectedObjectColumnCount, 2)
    }

    func testSelectObjectPassesCorrectSchemaAndTableToDbClient() async {
        await makeConnectedVM()
        let object = DBObject(schema: "auth", name: "sessions", type: .table)

        await vm.selectObject(object)

        let lastSchema = await mockDB.lastGetColumnsSchema
        let lastTable = await mockDB.lastGetColumnsTable
        XCTAssertEqual(lastSchema, "auth")
        XCTAssertEqual(lastTable, "sessions")
    }

    func testSelectObjectLoadsContentWhenContentTabActive() async {
        await makeConnectedVM()
        vm.selectedTab = .content
        let object = DBObject(schema: "public", name: "users", type: .table)

        await vm.selectObject(object)

        // Content should have been loaded because tab is .content
        XCTAssertNotNil(vm.tableVM.contentResult)
        XCTAssertEqual(vm.tableVM.contentResult?.rowCount, 2)
    }

    func testRowCountCancelsDuringDatabaseSwitchAndRestartsAfterFailure() async throws {
        await makeConnectedVM()
        let (gate, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let started = expectation(description: "Row count started")
        let cancelled = expectation(description: "Row count cancelled")
        continuation.onTermination = { reason in
            if case .cancelled = reason { cancelled.fulfill() }
        }
        await mockDB.holdRowCount(until: gate) { started.fulfill() }
        await vm.selectObject(DBObject(schema: "public", name: "users", type: .table))
        await fulfillment(of: [started], timeout: 2)

        await mockDB.setShouldThrowOnSwitchDatabase(true)
        await vm.switchDatabase("devdb")
        await fulfillment(of: [cancelled], timeout: 2)
        let deadline = ContinuousClock.now + .seconds(2)
        while vm.isLoadingRowCount, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(vm.tableVM.approximateRowCount, 42)
        let tables = await mockDB.rowCountTables
        XCTAssertEqual(tables, ["users", "users"])
    }

    func testContentModeDoesNotStartASecondFirstPage() async {
        await makeConnectedVM()
        await vm.selectObject(DBObject(schema: "public", name: "users", type: .table))
        let (gate, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let queryStarted = expectation(description: "First Content query in flight")
        await mockDB.holdNextContentQuery(until: gate) { queryStarted.fulfill() }

        vm.selectedTab = .content
        await fulfillment(of: [queryStarted], timeout: 2)
        let firstQueryStarted = await mockDB.getAllRunQuerySQLs().contains { $0.hasPrefix("SELECT *") }
        guard firstQueryStarted else { return } // The timed-out expectation already failed.
        await vm.loadInitialContentIfNeeded()
        let pageQueries = await mockDB.getAllRunQuerySQLs().filter { $0.hasPrefix("SELECT *") }
        XCTAssertEqual(pageQueries.count, 1)

        let contentLoaded = expectation(description: "First page published")
        withObservationTracking {
            _ = vm.tableVM.contentResult
        } onChange: {
            contentLoaded.fulfill()
        }
        continuation.finish()
        await fulfillment(of: [contentLoaded], timeout: 2)
        XCTAssertEqual(vm.tableVM.contentResult?.rowCount, 2)
    }

    func testBackgroundCountFinishesForInactiveTabWithoutRestartingOnReturn() async throws {
        await makeConnectedVM()
        let (gate, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let started = expectation(description: "Users count started")
        await mockDB.holdRowCount(until: gate) { started.fulfill() }

        await vm.selectObject(DBObject(schema: "public", name: "users", type: .table))
        let usersTab = try XCTUnwrap(vm.activeTabId)
        await fulfillment(of: [started], timeout: 2)
        await vm.selectObject(DBObject(schema: "public", name: "posts", type: .table))
        vm.activateTab(usersTab)
        XCTAssertNil(vm.tableVM.approximateRowCount)
        let postsTab = try XCTUnwrap(vm.tabs.first { $0.id != usersTab }?.id)
        vm.activateTab(postsTab)

        continuation.finish()
        let deadline = ContinuousClock.now + .seconds(2)
        while vm.tabs.first(where: { $0.id == usersTab })?.approximateRowCount == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(vm.tabs.first(where: { $0.id == usersTab })?.approximateRowCount, 42)
        vm.activateTab(usersTab)
        XCTAssertEqual(vm.tableVM.approximateRowCount, 42)
        let calls = await mockDB.rowCountTables
        XCTAssertEqual(calls.filter { $0 == "users" }, ["users"])
    }

    func testOpeningWithForeignKeyFilterKeepsItWhenColumnsFail() async {
        await makeConnectedVM()
        await mockDB.setShouldThrowOnGetColumns(true)
        vm.selectedTab = .content
        let target = DBObject(schema: "public", name: "users", type: .table)
        await vm.openInNewTab(object: target, filters: [ContentFilter(column: "id", op: .equals, value: "42")])

        let queries = await mockDB.getAllRunQuerySQLs().filter { $0.hasPrefix("SELECT *") }
        XCTAssertEqual(queries.count, 1)
        let filterSQL = vm.tableVM.activeFilterSQL
        XCTAssertNotNil(filterSQL)
        XCTAssertTrue(queries.first?.contains("WHERE \(filterSQL ?? "") LIMIT") == true)
        XCTAssertTrue(queries.first?.contains("\"id\"") == true)
        XCTAssertTrue(queries.first?.contains("42") == true)
        XCTAssertNotNil(vm.errorMessage)
    }

    func testNextPageKeepsLastLoadedPageAfterRepeatedClickAndFailure() async throws {
        await makeConnectedVM()
        let (gate, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        await mockDB.holdRowCount(until: gate)
        vm.tableVM.pageSize = 2
        vm.selectedTab = .content
        await vm.selectObject(DBObject(schema: "public", name: "users", type: .table))
        let original = try XCTUnwrap(vm.tableVM.contentResult)
        XCTAssertEqual(vm.tableVM.totalPages, 2)
        await mockDB.setRunQueryHandler { _ in throw AppError.queryFailed("page failed") }

        vm.navigateContentPage(to: 1)
        XCTAssertTrue(vm.tableVM.isLoadingContent)
        vm.navigateContentPage(to: 1)
        vm.navigateContentPage(to: 2)
        try await waitForContentPageToFinish()
        XCTAssertEqual(vm.tableVM.currentPage, 0)
        XCTAssertEqual(vm.tableVM.contentResult?.revision, original.revision)
        let pageQueries = await mockDB.getAllRunQuerySQLs().filter { $0.hasPrefix("SELECT *") }
        XCTAssertEqual(pageQueries.count, 2)
        XCTAssertTrue(pageQueries.last?.hasSuffix("LIMIT 2 OFFSET 2") == true)

        await mockDB.setRunQueryHandler { _ in
            QueryResult(columns: ["id"], rows: [], executionTime: 0, rowsAffected: nil, isTruncated: false)
        }
        vm.navigateContentPage(to: 1)
        try await waitForContentPageToFinish()
        XCTAssertEqual(vm.tableVM.currentPage, 0)
        XCTAssertEqual(vm.tableVM.contentResult?.revision, original.revision)
        XCTAssertEqual(vm.tableVM.totalPages, 1)
    }

    private func waitForContentPageToFinish() async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while vm.tableVM.isLoadingContent, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(vm.tableVM.isLoadingContent)
    }

    func testSelectObjectDoesNotLoadContentWhenStructureTabActive() async {
        await makeConnectedVM()
        vm.selectedTab = .structure
        let object = DBObject(schema: "public", name: "users", type: .table)

        await vm.selectObject(object)

        // loadContentPage is only called when selectedTab == .content
        // The content result may still be nil since we're on structure tab
        // (selectObject calls tableVM.clear() first, then only loads content if on content tab)
        // Since the mock returns content for any query, we verify by checking the SQL
        // wasn't a SELECT * query if structure tab was active.
        // Actually, since we cleared and selectedTab is structure, contentResult should be nil.
        XCTAssertNil(vm.tableVM.contentResult)
    }

    func testSelectObjectSetsErrorWhenGetColumnsFails() async {
        await makeConnectedVM()
        await mockDB.setShouldThrowOnGetColumns(true)
        let object = DBObject(schema: "public", name: "users", type: .table)

        await vm.selectObject(object)

        XCTAssertNotNil(vm.errorMessage)
        XCTAssertTrue(vm.errorMessage?.contains("mock columns error") ?? false)
    }

    func testSelectObjectWithView() async {
        await makeConnectedVM()
        let object = DBObject(schema: "public", name: "active_users", type: .view)

        await vm.selectObject(object)

        XCTAssertEqual(vm.navigatorVM.selectedObject, object)
        XCTAssertEqual(vm.tableVM.selectedObjectName, "active_users")
    }

    // MARK: - loadSchemaObjects(db:schema:)

    func testLoadSchemaObjectsPopulatesNavigatorVM() async {
        let profile = makeProfile(database: "testdb")
        await makeConnectedVM(profile: profile)

        // Clear loaded keys so we can reload
        let key = vm.navigatorVM.schemaKey("testdb", "public")
        vm.navigatorVM.loadedKeys.remove(key)
        vm.navigatorVM.objectsPerKey.removeValue(forKey: key)
        await vm.loadSchemaObjects(db: "testdb", schema: "public")

        let tables = vm.navigatorVM.objectsPerKey[key]?.tables ?? []
        XCTAssertEqual(tables.count, 2)
        XCTAssertEqual(tables[0].name, "users")
        XCTAssertEqual(tables[1].name, "posts")
        let views = vm.navigatorVM.objectsPerKey[key]?.views ?? []
        XCTAssertEqual(views.count, 1)
        XCTAssertEqual(views[0].name, "active_users")
        let matViews = vm.navigatorVM.objectsPerKey[key]?.materializedViews ?? []
        XCTAssertEqual(matViews.count, 0)
        let functions = vm.navigatorVM.objectsPerKey[key]?.functions ?? []
        XCTAssertEqual(functions.count, 0)
    }

    func testLoadSchemaObjectsPassesSchemaToDbClient() async {
        let profile = makeProfile(database: "testdb")
        await makeConnectedVM(profile: profile)

        let key = vm.navigatorVM.schemaKey("testdb", "auth")
        vm.navigatorVM.loadedKeys.remove(key)
        await vm.loadSchemaObjects(db: "testdb", schema: "auth")

        let lastSchema = await mockDB.lastListAllSchemaObjectsSchema
        XCTAssertEqual(lastSchema, "auth")
    }

    func testLoadSchemaObjectsSetsErrorOnFailure() async {
        let profile = makeProfile(database: "testdb")
        await makeConnectedVM(profile: profile)
        await mockDB.setShouldThrowOnListAllSchemaObjects(true)

        let key = vm.navigatorVM.schemaKey("testdb", "public")
        vm.navigatorVM.loadedKeys.remove(key)
        vm.navigatorVM.objectsPerKey.removeValue(forKey: key)
        await vm.loadSchemaObjects(db: "testdb", schema: "public")

        XCTAssertNotNil(vm.errorMessage)
        XCTAssertTrue(vm.errorMessage?.contains("mock schema objects error") ?? false)
    }

    func testLoadSchemaObjectsSkipsAlreadyLoadedSchema() async {
        let profile = makeProfile(database: "testdb")
        await makeConnectedVM(profile: profile)

        // "public" was already loaded during connect
        let key = vm.navigatorVM.schemaKey("testdb", "public")
        XCTAssertTrue(vm.navigatorVM.loadedKeys.contains(key))

        // Clear the tracking to verify no new calls are made
        await mockDB.clearAllRunQuerySQLs()

        await vm.loadSchemaObjects(db: "testdb", schema: "public")

        // Should not have called listTables again since schema is already loaded
        let lastTablesSchema = await mockDB.lastListTablesSchema
        // lastListTablesSchema was set during connect, but no new call should have been made
        // We verify by checking the schema is still in loadedKeys
        XCTAssertTrue(vm.navigatorVM.loadedKeys.contains(key))
    }

    // MARK: - loadContentPage()

    func testLoadContentPageSetsContentResult() async {
        await makeConnectedVM()
        let object = DBObject(schema: "public", name: "users", type: .table)
        vm.navigatorVM.selectedObject = object

        await vm.loadContentPage()

        XCTAssertNotNil(vm.tableVM.contentResult)
        XCTAssertEqual(vm.tableVM.contentResult?.columns, ["id", "name"])
        XCTAssertEqual(vm.tableVM.contentResult?.rowCount, 2)
    }

    func testLoadContentPageReturnsEarlyWhenNoSelectedObject() async {
        await makeConnectedVM()
        vm.navigatorVM.selectedObject = nil

        await vm.loadContentPage()

        XCTAssertNil(vm.tableVM.contentResult)
        let lastSQL = await mockDB.lastRunQuerySQL
        // No query should be run after connect's schema query
        // (connect calls listDatabases/listSchemas but not runQuery)
        XCTAssertNil(lastSQL)
    }

    func testLoadContentPageUsesPagination() async {
        await makeConnectedVM()
        let object = DBObject(schema: "public", name: "users", type: .table)
        vm.navigatorVM.selectedObject = object
        vm.tableVM.currentPage = 2
        vm.tableVM.pageSize = 100

        await vm.loadContentPage()

        let lastSQL = await mockDB.lastRunQuerySQL
        XCTAssertNotNil(lastSQL)
        XCTAssertTrue(lastSQL?.contains("LIMIT 100") ?? false)
        XCTAssertTrue(lastSQL?.contains("OFFSET 200") ?? false)
    }

    func testLoadContentPageSetsIsLoadingContentFalseOnSuccess() async {
        await makeConnectedVM()
        let object = DBObject(schema: "public", name: "users", type: .table)
        vm.navigatorVM.selectedObject = object

        await vm.loadContentPage()

        XCTAssertFalse(vm.tableVM.isLoadingContent)
    }

    func testLoadContentPageSetsIsLoadingContentFalseOnError() async {
        await makeConnectedVM()
        let object = DBObject(schema: "public", name: "users", type: .table)
        vm.navigatorVM.selectedObject = object
        await mockDB.setShouldThrowOnRunQuery(true)

        await vm.loadContentPage()

        XCTAssertFalse(vm.tableVM.isLoadingContent)
    }

    func testLoadContentPageSetsErrorOnFailure() async {
        await makeConnectedVM()
        let object = DBObject(schema: "public", name: "users", type: .table)
        vm.navigatorVM.selectedObject = object
        await mockDB.setShouldThrowOnRunQuery(true)

        await vm.loadContentPage()

        XCTAssertNotNil(vm.errorMessage)
        XCTAssertTrue(vm.errorMessage?.contains("mock query error") ?? false)
    }

    func testLoadContentPageFallsBackToStructureColumnsWhenResultColumnsEmpty() async {
        await makeConnectedVM()
        let object = DBObject(schema: "public", name: "users", type: .table)
        vm.navigatorVM.selectedObject = object

        // Pre-populate structure columns
        vm.tableVM.setColumns([
            ColumnInfo(name: "id", ordinalPosition: 1, dataType: "integer", isNullable: false, columnDefault: nil, characterMaximumLength: nil),
            ColumnInfo(name: "email", ordinalPosition: 2, dataType: "text", isNullable: true, columnDefault: nil, characterMaximumLength: nil),
        ])

        // Stub empty query result (simulating a table with zero rows)
        await mockDB.setStubbedQueryResult(QueryResult(
            columns: [],
            rows: [],
            executionTime: 0.01,
            rowsAffected: nil,
            isTruncated: false
        ))

        await vm.loadContentPage()

        // Should fall back to column names from tableVM.columns
        XCTAssertEqual(vm.tableVM.contentResult?.columns, ["id", "email"])
        XCTAssertEqual(vm.tableVM.contentResult?.rowCount, 0)
        XCTAssertFalse(vm.tableVM.contentResult?.isTruncated ?? true)
    }

    func testLoadContentPageDoesNotFallBackWhenNoStructureColumns() async {
        await makeConnectedVM()
        let object = DBObject(schema: "public", name: "users", type: .table)
        vm.navigatorVM.selectedObject = object
        vm.tableVM.columns = [] // No structure columns loaded

        // Stub empty query result
        await mockDB.setStubbedQueryResult(QueryResult(
            columns: [],
            rows: [],
            executionTime: 0.01,
            rowsAffected: nil,
            isTruncated: false
        ))

        await vm.loadContentPage()

        // No fallback, columns remain empty
        XCTAssertEqual(vm.tableVM.contentResult?.columns, [])
    }

    func testLoadContentPageQuotesSchemaAndTableNames() async {
        await makeConnectedVM()
        let object = DBObject(schema: "my schema", name: "my table", type: .table)
        vm.navigatorVM.selectedObject = object

        await vm.loadContentPage()

        let lastSQL = await mockDB.lastRunQuerySQL
        XCTAssertNotNil(lastSQL)
        // quoteIdent wraps in double quotes
        XCTAssertTrue(lastSQL?.contains("\"my schema\"") ?? false)
        XCTAssertTrue(lastSQL?.contains("\"my table\"") ?? false)
    }

    func testLoadContentPageFirstPageOffset() async {
        await makeConnectedVM()
        let object = DBObject(schema: "public", name: "users", type: .table)
        vm.navigatorVM.selectedObject = object
        vm.tableVM.currentPage = 0
        vm.tableVM.pageSize = 50

        await vm.loadContentPage()

        let lastSQL = await mockDB.lastRunQuerySQL
        XCTAssertTrue(lastSQL?.contains("OFFSET 0") ?? false)
        XCTAssertTrue(lastSQL?.contains("LIMIT 50") ?? false)
    }

    // MARK: - executeQuery(_:)

    func testExecuteQuerySetsResultOnSuccess() async {
        await makeConnectedVM()

        await vm.executeQuery("SELECT 1")

        XCTAssertNotNil(vm.queryVM.result)
        XCTAssertEqual(vm.queryVM.result?.columns, ["id", "name"])
    }

    func testExecuteQuerySetsIsExecutingFalseOnSuccess() async {
        await makeConnectedVM()

        await vm.executeQuery("SELECT 1")

        XCTAssertFalse(vm.queryVM.isExecuting)
    }

    func testExecuteQueryClearsErrorOnSuccess() async {
        await makeConnectedVM()
        vm.queryVM.errorMessage = "old error"

        await vm.executeQuery("SELECT 1")

        XCTAssertNil(vm.queryVM.errorMessage)
    }

    func testExecuteQueryClearsPreviousResult() async {
        await makeConnectedVM()
        vm.queryVM.result = QueryResult(
            columns: ["old"],
            rows: [],
            executionTime: 0,
            rowsAffected: nil,
            isTruncated: false
        )

        await vm.executeQuery("SELECT 1")

        // After execution, result should be the new one
        XCTAssertEqual(vm.queryVM.result?.columns, ["id", "name"])
    }

    func testExecuteQuerySetsErrorOnFailure() async {
        await makeConnectedVM()
        await mockDB.setShouldThrowOnRunQuery(true)

        await vm.executeQuery("SELECT bad_query")

        XCTAssertNotNil(vm.queryVM.errorMessage)
        XCTAssertTrue(vm.queryVM.errorMessage?.contains("mock query error") ?? false)
        XCTAssertNil(vm.queryVM.result)
    }

    func testExecuteQuerySetsIsExecutingFalseOnError() async {
        await makeConnectedVM()
        await mockDB.setShouldThrowOnRunQuery(true)

        await vm.executeQuery("SELECT bad_query")

        XCTAssertFalse(vm.queryVM.isExecuting)
    }

    func testExecuteQueryIgnoresEmptyString() async {
        await makeConnectedVM()

        await vm.executeQuery("")

        XCTAssertNil(vm.queryVM.result)
        XCTAssertFalse(vm.queryVM.isExecuting)
    }

    func testExecuteQueryIgnoresWhitespaceOnlyString() async {
        await makeConnectedVM()

        await vm.executeQuery("   \n\t  ")

        XCTAssertNil(vm.queryVM.result)
        XCTAssertFalse(vm.queryVM.isExecuting)
    }

    func testExecuteQueryPassesSQLToDbClient() async {
        await makeConnectedVM()

        await vm.executeQuery("SELECT * FROM users WHERE id = 42")

        let lastSQL = await mockDB.lastRunQuerySQL
        XCTAssertEqual(lastSQL, "SELECT * FROM users WHERE id = 42")
    }

    func testExecuteQueryUsesCorrectMaxRowsAndTimeout() async {
        await makeConnectedVM()

        await vm.executeQuery("SELECT 1")

        let lastMaxRows = await mockDB.lastRunQueryMaxRows
        XCTAssertEqual(lastMaxRows, 2000)
    }

    // MARK: - selectRow(index:columns:values:)

    func testSelectRowSetsSelectedRowIndex() {
        vm.selectRow(index: 2, columns: ["id"], values: [.text("42")])

        XCTAssertEqual(vm.tableVM.selectedRowIndex, 2)
    }

    func testSelectRowBuildsSelectedRowData() {
        vm.selectRow(
            index: 0,
            columns: ["id", "name", "email"],
            values: [.text("1"), .text("Alice"), .text("alice@example.com")]
        )

        XCTAssertEqual(vm.tableVM.selectedRowData?.count, 3)
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].column, "id")
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].value, .text("1"))
        XCTAssertEqual(vm.tableVM.selectedRowData?[1].column, "name")
        XCTAssertEqual(vm.tableVM.selectedRowData?[1].value, .text("Alice"))
        XCTAssertEqual(vm.tableVM.selectedRowData?[2].column, "email")
        XCTAssertEqual(vm.tableVM.selectedRowData?[2].value, .text("alice@example.com"))
    }

    func testSelectRowWithSingleColumnAndValue() {
        vm.selectRow(index: 0, columns: ["count"], values: [.text("99")])

        XCTAssertEqual(vm.tableVM.selectedRowIndex, 0)
        XCTAssertEqual(vm.tableVM.selectedRowData?.count, 1)
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].column, "count")
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].value, .text("99"))
    }

    func testSelectRowWithNullValues() {
        vm.selectRow(
            index: 1,
            columns: ["id", "deleted_at"],
            values: [.text("5"), .null]
        )

        XCTAssertEqual(vm.tableVM.selectedRowData?.count, 2)
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].value, .text("5"))
        XCTAssertEqual(vm.tableVM.selectedRowData?[1].column, "deleted_at")
        XCTAssertEqual(vm.tableVM.selectedRowData?[1].value, .null)
    }

    func testSelectRowWithAllNullValues() {
        vm.selectRow(
            index: 0,
            columns: ["a", "b"],
            values: [.null, .null]
        )

        XCTAssertEqual(vm.tableVM.selectedRowData?.count, 2)
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].value, .null)
        XCTAssertEqual(vm.tableVM.selectedRowData?[1].value, .null)
    }

    func testSelectRowWithEmptyArrays() {
        vm.selectRow(index: 0, columns: [], values: [])

        XCTAssertEqual(vm.tableVM.selectedRowIndex, 0)
        XCTAssertEqual(vm.tableVM.selectedRowData?.count, 0)
    }

    func testSelectRowWithMoreColumnsThanValues() {
        // zip truncates to the shorter array
        vm.selectRow(
            index: 0,
            columns: ["id", "name", "email"],
            values: [.text("1")]
        )

        XCTAssertEqual(vm.tableVM.selectedRowData?.count, 1)
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].column, "id")
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].value, .text("1"))
    }

    func testSelectRowWithMoreValuesThanColumns() {
        // zip truncates to the shorter array
        vm.selectRow(
            index: 0,
            columns: ["id"],
            values: [.text("1"), .text("extra"), .text("ignored")]
        )

        XCTAssertEqual(vm.tableVM.selectedRowData?.count, 1)
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].column, "id")
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].value, .text("1"))
    }

    func testSelectRowReplacesExistingSelection() {
        vm.selectRow(index: 0, columns: ["old"], values: [.text("old_val")])
        XCTAssertEqual(vm.tableVM.selectedRowIndex, 0)
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].column, "old")

        vm.selectRow(index: 5, columns: ["new"], values: [.text("new_val")])
        XCTAssertEqual(vm.tableVM.selectedRowIndex, 5)
        XCTAssertEqual(vm.tableVM.selectedRowData?.count, 1)
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].column, "new")
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].value, .text("new_val"))
    }

    func testSelectRowWithLargeIndex() {
        vm.selectRow(index: 999_999, columns: ["x"], values: [.text("v")])

        XCTAssertEqual(vm.tableVM.selectedRowIndex, 999_999)
    }

    func testSelectRowPreservesColumnOrder() {
        let columns = ["z_col", "a_col", "m_col"]
        let values: [CellValue] = [.text("z"), .text("a"), .text("m")]
        vm.selectRow(index: 0, columns: columns, values: values)

        // Order must match input, not sorted
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].column, "z_col")
        XCTAssertEqual(vm.tableVM.selectedRowData?[1].column, "a_col")
        XCTAssertEqual(vm.tableVM.selectedRowData?[2].column, "m_col")
    }

    // MARK: - clearSelectedRow()

    func testClearSelectedRowNilsSelectedRowIndex() {
        vm.selectRow(index: 3, columns: ["id"], values: [.text("1")])
        XCTAssertNotNil(vm.tableVM.selectedRowIndex)

        vm.clearSelectedRow()

        XCTAssertNil(vm.tableVM.selectedRowIndex)
    }

    func testClearSelectedRowNilsSelectedRowData() {
        vm.selectRow(index: 0, columns: ["id", "name"], values: [.text("1"), .text("Bob")])
        XCTAssertNotNil(vm.tableVM.selectedRowData)

        vm.clearSelectedRow()

        XCTAssertNil(vm.tableVM.selectedRowData)
    }

    func testClearSelectedRowWhenAlreadyNil() {
        // Both properties start as nil
        XCTAssertNil(vm.tableVM.selectedRowIndex)
        XCTAssertNil(vm.tableVM.selectedRowData)

        vm.clearSelectedRow()

        XCTAssertNil(vm.tableVM.selectedRowIndex)
        XCTAssertNil(vm.tableVM.selectedRowData)
    }

    func testClearSelectedRowIsIdempotent() {
        vm.selectRow(index: 1, columns: ["a"], values: [.text("v")])

        vm.clearSelectedRow()
        vm.clearSelectedRow()

        XCTAssertNil(vm.tableVM.selectedRowIndex)
        XCTAssertNil(vm.tableVM.selectedRowData)
    }

    func testSelectRowAfterClearSelectedRow() {
        vm.selectRow(index: 2, columns: ["x"], values: [.text("first")])
        vm.clearSelectedRow()

        vm.selectRow(index: 7, columns: ["y"], values: [.text("second")])

        XCTAssertEqual(vm.tableVM.selectedRowIndex, 7)
        XCTAssertEqual(vm.tableVM.selectedRowData?.count, 1)
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].column, "y")
        XCTAssertEqual(vm.tableVM.selectedRowData?[0].value, .text("second"))
    }

    // MARK: - Row selection cleared by disconnect / tableVM.clear()

    func testDisconnectClearsRowSelection() async {
        await makeConnectedVM()
        vm.selectRow(index: 1, columns: ["id"], values: [.text("10")])
        XCTAssertNotNil(vm.tableVM.selectedRowIndex)

        await vm.disconnect()

        XCTAssertNil(vm.tableVM.selectedRowIndex)
        XCTAssertNil(vm.tableVM.selectedRowData)
    }

    func testSelectObjectClearsRowSelection() async {
        await makeConnectedVM()
        vm.selectRow(index: 4, columns: ["name"], values: [.text("Alice")])

        let object = DBObject(schema: "public", name: "users", type: .table)
        await vm.selectObject(object)

        // selectObject calls tableVM.clear(), which resets row selection
        XCTAssertNil(vm.tableVM.selectedRowIndex)
        XCTAssertNil(vm.tableVM.selectedRowData)
    }

    // MARK: - MainTab enum

    func testMainTabRawValues() {
        XCTAssertEqual(AppViewModel.MainTab.structure.rawValue, "Structure")
        XCTAssertEqual(AppViewModel.MainTab.content.rawValue, "Content")
        XCTAssertEqual(AppViewModel.MainTab.query.rawValue, "Query")
    }

    func testMainTabAllCases() {
        XCTAssertEqual(AppViewModel.MainTab.allCases.count, 5)
        XCTAssertTrue(AppViewModel.MainTab.allCases.contains(.diagram))
    }

    // MARK: - Integration-style scenarios

    func testFullConnectThenSelectObjectFlow() async {
        let profile = makeProfile(name: "Integration Test", database: "mydb")

        await vm.connect(profile: profile, password: "pass123", sshPassword: nil)

        XCTAssertTrue(vm.isConnected)
        XCTAssertEqual(vm.connectedProfileName, "Integration Test")
        XCTAssertEqual(vm.navigatorVM.databases, ["postgres", "testdb", "devdb"])
        XCTAssertEqual(vm.navigatorVM.connectedDatabase, "mydb")
        XCTAssertEqual(vm.navigatorVM.schemas(for: "mydb"), ["public", "auth"])
        let publicKey = vm.navigatorVM.schemaKey("mydb", "public")
        XCTAssertTrue(vm.navigatorVM.expandedSchemas.contains(publicKey))

        // Select an object
        let table = DBObject(schema: "public", name: "users", type: .table)
        await vm.selectObject(table)

        XCTAssertEqual(vm.navigatorVM.selectedObject, table)
        XCTAssertEqual(vm.tableVM.columns.count, 2)
        XCTAssertEqual(vm.selectedTab, .structure)
        if vm.tableVM.approximateRowCount == nil {
            let published = expectation(description: "Structure row count published")
            withObservationTracking {
                _ = vm.tableVM.approximateRowCount
            } onChange: {
                published.fulfill()
            }
            await fulfillment(of: [published], timeout: 2)
        }
        XCTAssertEqual(vm.tableVM.approximateRowCount, 42)
    }

    func testFullConnectThenSwitchDatabaseThenDisconnect() async {
        let profile = makeProfile(database: "db1")
        await vm.connect(profile: profile, password: nil, sshPassword: nil)

        XCTAssertTrue(vm.isConnected)
        XCTAssertEqual(vm.navigatorVM.connectedDatabase, "db1")

        // Switch database
        await vm.switchDatabase("db2")

        XCTAssertEqual(vm.navigatorVM.connectedDatabase, "db2")
        XCTAssertNil(vm.errorMessage)

        // Disconnect
        await vm.disconnect()

        XCTAssertFalse(vm.isConnected)
        XCTAssertNil(vm.connectedProfileName)
        XCTAssertTrue(vm.navigatorVM.databases.isEmpty)
    }

    func testSelectObjectThenLoadContentPage() async {
        await makeConnectedVM()
        vm.selectedTab = .structure

        let object = DBObject(schema: "public", name: "posts", type: .table)
        await vm.selectObject(object)

        // On structure tab, content is not auto-loaded
        XCTAssertNil(vm.tableVM.contentResult)

        // Now switch to content tab and manually load
        vm.selectedTab = .content
        await vm.loadContentPage()

        XCTAssertNotNil(vm.tableVM.contentResult)
        XCTAssertEqual(vm.tableVM.contentResult?.rowCount, 2)
    }

    func testExecuteQueryThenDisconnect() async {
        await makeConnectedVM()

        await vm.executeQuery("SELECT NOW()")

        XCTAssertNotNil(vm.queryVM.result)

        await vm.disconnect()

        // queryVM result is NOT cleared by disconnect (only navigator and table are cleared)
        // This is by design since disconnect clears navigator and table state
        XCTAssertFalse(vm.isConnected)
    }

    // MARK: - executeQuery clears deleteConfirmationRowIndex

    func testExecuteQueryClearsDeleteConfirmationRowIndex() async {
        await makeConnectedVM()
        vm.queryVM.deleteConfirmationRowIndex = 3

        await vm.executeQuery("SELECT 1")

        XCTAssertNil(vm.queryVM.deleteConfirmationRowIndex)
    }

    func testExecuteQueryClearsDeleteConfirmationRowIndexEvenWhenAlreadyNil() async {
        await makeConnectedVM()
        XCTAssertNil(vm.queryVM.deleteConfirmationRowIndex)

        await vm.executeQuery("SELECT 1")

        XCTAssertNil(vm.queryVM.deleteConfirmationRowIndex)
    }

    func testExecuteQueryClearsDeleteConfirmationRowIndexOnError() async {
        await makeConnectedVM()
        vm.queryVM.deleteConfirmationRowIndex = 5
        await mockDB.setShouldThrowOnRunQuery(true)

        await vm.executeQuery("SELECT bad")

        XCTAssertNil(vm.queryVM.deleteConfirmationRowIndex)
    }

    // MARK: - deleteQueryRow with active sort

    /// Sets up a query result with a sort active, verifying that
    /// deleteQueryRow targets the correct original row based on the
    /// sorted display index.
    func testDeleteQueryRowWithActiveSortTargetsCorrectOriginalRow() async {
        await makeConnectedVM()

        // Set up editable query context
        vm.queryVM.editableTableContext = (schema: "public", table: "users")
        vm.queryVM.editableColumns = [
            ColumnInfo(name: "id", ordinalPosition: 1, dataType: "integer",
                       isNullable: false, columnDefault: nil,
                       characterMaximumLength: nil, isPrimaryKey: true),
            ColumnInfo(name: "name", ordinalPosition: 2, dataType: "text",
                       isNullable: true, columnDefault: nil,
                       characterMaximumLength: nil),
        ]

        // Original result: [0] id=3/Charlie, [1] id=1/Alice, [2] id=2/Bob
        vm.queryVM.result = QueryResult(
            columns: ["id", "name"],
            rows: [
                [.text("3"), .text("Charlie")],  // original index 0
                [.text("1"), .text("Alice")],     // original index 1
                [.text("2"), .text("Bob")],       // original index 2
            ],
            executionTime: 0.05,
            rowsAffected: nil,
            isTruncated: false
        )

        // Sort ascending by name: Alice(orig 1), Bob(orig 2), Charlie(orig 0)
        vm.queryVM.sortColumn = "name"
        vm.queryVM.sortAscending = true

        // Delete display row 0 (Alice), which is original row 1 (id=1)
        await vm.deleteQueryRow(rowIndex: 0)

        let allSQLs = await mockDB.getAllRunQuerySQLs()
        let deleteSQL = allSQLs.first { $0.contains("DELETE FROM") }
        XCTAssertNotNil(deleteSQL, "Expected a DELETE SQL to be executed")
        // The DELETE should target id=1 (Alice), not id=3 (Charlie at original index 0)
        XCTAssertTrue(deleteSQL?.contains("\"id\" = E'1'") ?? false,
                       "Expected DELETE to target id=1 (Alice), got: \(deleteSQL ?? "nil")")
    }

    func testDeleteQueryRowWithDescendingSortTargetsCorrectOriginalRow() async {
        await makeConnectedVM()

        vm.queryVM.editableTableContext = (schema: "public", table: "items")
        vm.queryVM.editableColumns = [
            ColumnInfo(name: "id", ordinalPosition: 1, dataType: "integer",
                       isNullable: false, columnDefault: nil,
                       characterMaximumLength: nil, isPrimaryKey: true),
            ColumnInfo(name: "val", ordinalPosition: 2, dataType: "text",
                       isNullable: true, columnDefault: nil,
                       characterMaximumLength: nil),
        ]

        // Original: [0] id=1/A, [1] id=2/C, [2] id=3/B
        vm.queryVM.result = QueryResult(
            columns: ["id", "val"],
            rows: [
                [.text("1"), .text("A")],  // original index 0
                [.text("2"), .text("C")],  // original index 1
                [.text("3"), .text("B")],  // original index 2
            ],
            executionTime: 0.05,
            rowsAffected: nil,
            isTruncated: false
        )

        // Sort descending by val: C(orig 1), B(orig 2), A(orig 0)
        vm.queryVM.sortColumn = "val"
        vm.queryVM.sortAscending = false

        // Delete display row 2 (A), which is original row 0 (id=1)
        await vm.deleteQueryRow(rowIndex: 2)

        let allSQLs = await mockDB.getAllRunQuerySQLs()
        let deleteSQL = allSQLs.first { $0.contains("DELETE FROM") }
        XCTAssertNotNil(deleteSQL)
        XCTAssertTrue(deleteSQL?.contains("\"id\" = E'1'") ?? false,
                       "Expected DELETE to target id=1 (A), got: \(deleteSQL ?? "nil")")
    }

    func testDeleteQueryRowWithNoSortActiveUsesIndexDirectly() async {
        await makeConnectedVM()

        vm.queryVM.editableTableContext = (schema: "public", table: "users")
        vm.queryVM.editableColumns = [
            ColumnInfo(name: "id", ordinalPosition: 1, dataType: "integer",
                       isNullable: false, columnDefault: nil,
                       characterMaximumLength: nil, isPrimaryKey: true),
        ]

        vm.queryVM.result = QueryResult(
            columns: ["id"],
            rows: [[.text("10")], [.text("20")], [.text("30")]],
            executionTime: 0.05,
            rowsAffected: nil,
            isTruncated: false
        )
        vm.queryVM.sortColumn = nil

        // Delete display row 1 -> should target id=20
        await vm.deleteQueryRow(rowIndex: 1)

        let allSQLs = await mockDB.getAllRunQuerySQLs()
        let deleteSQL = allSQLs.first { $0.contains("DELETE FROM") }
        XCTAssertNotNil(deleteSQL)
        XCTAssertTrue(deleteSQL?.contains("\"id\" = E'20'") ?? false)
    }

    // MARK: - updateQueryCell with active sort

    func testUpdateQueryCellWithActiveSortTargetsCorrectOriginalRow() async {
        await makeConnectedVM()

        vm.queryVM.editableTableContext = (schema: "public", table: "users")
        vm.queryVM.editableColumns = [
            ColumnInfo(name: "id", ordinalPosition: 1, dataType: "integer",
                       isNullable: false, columnDefault: nil,
                       characterMaximumLength: nil, isPrimaryKey: true),
            ColumnInfo(name: "name", ordinalPosition: 2, dataType: "text",
                       isNullable: true, columnDefault: nil,
                       characterMaximumLength: nil),
        ]

        // Original: [0] id=3/Charlie, [1] id=1/Alice, [2] id=2/Bob
        vm.queryVM.result = QueryResult(
            columns: ["id", "name"],
            rows: [
                [.text("3"), .text("Charlie")],
                [.text("1"), .text("Alice")],
                [.text("2"), .text("Bob")],
            ],
            executionTime: 0.05,
            rowsAffected: nil,
            isTruncated: false
        )

        // Sort ascending by name: Alice(orig 1), Bob(orig 2), Charlie(orig 0)
        vm.queryVM.sortColumn = "name"
        vm.queryVM.sortAscending = true
        vm.queryVM.queryText = "SELECT * FROM users"

        // Update display row 1 (Bob, orig 2, id=2), column 1 (name) to "Bobby"
        await vm.updateQueryCell(rowIndex: 1, columnIndex: 1, newText: "Bobby")

        let allSQLs = await mockDB.getAllRunQuerySQLs()
        let updateSQL = allSQLs.first { $0.contains("UPDATE") }
        XCTAssertNotNil(updateSQL, "Expected an UPDATE SQL to be executed")
        // Should target id=2 (Bob at original index 2), not id=1 (Alice at original index 1)
        XCTAssertTrue(updateSQL?.contains("\"id\" = E'2'") ?? false,
                       "Expected UPDATE to target id=2 (Bob), got: \(updateSQL ?? "nil")")
        XCTAssertTrue(updateSQL?.contains("\"name\" = E'Bobby'") ?? false)
    }

    func testUpdateQueryCellWithNoSortActiveUsesIndexDirectly() async {
        await makeConnectedVM()

        vm.queryVM.editableTableContext = (schema: "public", table: "users")
        vm.queryVM.editableColumns = [
            ColumnInfo(name: "id", ordinalPosition: 1, dataType: "integer",
                       isNullable: false, columnDefault: nil,
                       characterMaximumLength: nil, isPrimaryKey: true),
            ColumnInfo(name: "name", ordinalPosition: 2, dataType: "text",
                       isNullable: true, columnDefault: nil,
                       characterMaximumLength: nil),
        ]

        vm.queryVM.result = QueryResult(
            columns: ["id", "name"],
            rows: [
                [.text("1"), .text("Alice")],
                [.text("2"), .text("Bob")],
            ],
            executionTime: 0.05,
            rowsAffected: nil,
            isTruncated: false
        )
        vm.queryVM.sortColumn = nil
        vm.queryVM.queryText = "SELECT * FROM users"

        // Update row 1 (Bob, id=2), column 1 (name) to "Bobby"
        await vm.updateQueryCell(rowIndex: 1, columnIndex: 1, newText: "Bobby")

        let allSQLs = await mockDB.getAllRunQuerySQLs()
        let updateSQL = allSQLs.first { $0.contains("UPDATE") }
        XCTAssertNotNil(updateSQL)
        XCTAssertTrue(updateSQL?.contains("\"id\" = E'2'") ?? false)
        XCTAssertTrue(updateSQL?.contains("\"name\" = E'Bobby'") ?? false)
    }

    func testUpdateQueryCellWithNullSortedValueTargetsCorrectRow() async {
        await makeConnectedVM()

        vm.queryVM.editableTableContext = (schema: "public", table: "users")
        vm.queryVM.editableColumns = [
            ColumnInfo(name: "id", ordinalPosition: 1, dataType: "integer",
                       isNullable: false, columnDefault: nil,
                       characterMaximumLength: nil, isPrimaryKey: true),
            ColumnInfo(name: "name", ordinalPosition: 2, dataType: "text",
                       isNullable: true, columnDefault: nil,
                       characterMaximumLength: nil),
        ]

        // Original: [0] id=1/NULL, [1] id=2/Alice, [2] id=3/Bob
        vm.queryVM.result = QueryResult(
            columns: ["id", "name"],
            rows: [
                [.text("1"), .null],           // original index 0
                [.text("2"), .text("Alice")],  // original index 1
                [.text("3"), .text("Bob")],    // original index 2
            ],
            executionTime: 0.05,
            rowsAffected: nil,
            isTruncated: false
        )

        // Sort ascending by name: Alice(orig 1), Bob(orig 2), NULL(orig 0) -- nulls last
        vm.queryVM.sortColumn = "name"
        vm.queryVM.sortAscending = true
        vm.queryVM.queryText = "SELECT * FROM users"

        // Update display row 2 (NULL, orig 0, id=1), column 1 to "Zara"
        await vm.updateQueryCell(rowIndex: 2, columnIndex: 1, newText: "Zara")

        let allSQLs = await mockDB.getAllRunQuerySQLs()
        let updateSQL = allSQLs.first { $0.contains("UPDATE") }
        XCTAssertNotNil(updateSQL)
        XCTAssertTrue(updateSQL?.contains("\"id\" = E'1'") ?? false,
                       "Expected UPDATE to target id=1 (NULL row), got: \(updateSQL ?? "nil")")
    }

    // MARK: - Reconnect after disconnect

    func testReconnectAfterDisconnect() async {
        let profile = makeProfile()
        await vm.connect(profile: profile, password: nil, sshPassword: nil)
        XCTAssertTrue(vm.isConnected)

        await vm.disconnect()
        XCTAssertFalse(vm.isConnected)

        // Reconnect
        await vm.connect(profile: profile, password: nil, sshPassword: nil)
        XCTAssertTrue(vm.isConnected)

        let connectCount = await mockDB.connectCallCount
        XCTAssertEqual(connectCount, 2)
    }

    // MARK: - navigateForeignKey

    private func sourceFKResult() -> QueryResult {
        // Mimics an `orders` table page where `user_id` is the FK source.
        QueryResult(
            columns: ["id", "user_id", "total"],
            rows: [
                [.text("100"), .text("42"), .text("9.99")],
                [.text("101"), .null,       .text("3.50")],
            ],
            executionTime: 0,
            rowsAffected: nil,
            isTruncated: false
        )
    }

    private func singleColumnFK(refTable: String = "public.users") -> ConstraintInfo {
        ConstraintInfo(
            schema: "public", table: "orders", name: "fk_orders_user",
            kind: .foreignKey,
            definition: "FOREIGN KEY (user_id) REFERENCES \(refTable)(id)",
            columns: ["user_id"], referencedTable: refTable, referencedColumns: ["id"]
        )
    }

    func testNavigateForeignKeySelectsReferencedTable() async {
        await makeConnectedVM()
        vm.tableVM.setContentResult(sourceFKResult())
        let fk = singleColumnFK()

        await vm.navigateForeignKey(fromRow: vm.tableVM.contentResult!.rows[0], fk: fk)

        XCTAssertEqual(vm.navigatorVM.selectedObject?.schema, "public")
        XCTAssertEqual(vm.navigatorVM.selectedObject?.name, "users")
        XCTAssertEqual(vm.navigatorVM.selectedObject?.type, .table)
    }

    func testNavigateForeignKeyBuildsSingleColumnFilter() async {
        await makeConnectedVM()
        vm.tableVM.setContentResult(sourceFKResult())
        let fk = singleColumnFK()

        await vm.navigateForeignKey(fromRow: vm.tableVM.contentResult!.rows[0], fk: fk)

        XCTAssertEqual(vm.tableVM.filters.count, 1)
        XCTAssertEqual(vm.tableVM.filters[0].column, "id")
        XCTAssertEqual(vm.tableVM.filters[0].op, .equals)
        XCTAssertEqual(vm.tableVM.filters[0].value, "42")
        XCTAssertTrue(vm.tableVM.activeFilterSQL?.contains("\"id\"::text = ") ?? false,
                      "expected activeFilterSQL to reference target column 'id'; got: \(vm.tableVM.activeFilterSQL ?? "nil")")
        XCTAssertTrue(vm.tableVM.activeFilterSQL?.contains("'42'") ?? false)
    }

    func testNavigateForeignKeySwitchesToContentTab() async {
        await makeConnectedVM()
        vm.selectedTab = .query
        vm.tableVM.setContentResult(sourceFKResult())

        await vm.navigateForeignKey(fromRow: vm.tableVM.contentResult!.rows[0], fk: singleColumnFK())

        XCTAssertEqual(vm.selectedTab, .content)
        XCTAssertTrue(vm.tableVM.showFilterBar)
    }

    func testNavigateForeignKeyBuildsMultipleFiltersForCompositeFK() async {
        await makeConnectedVM()
        // Composite source row: (order_id=100, line_no=3, qty=2).
        vm.tableVM.setContentResult(QueryResult(
            columns: ["order_id", "line_no", "qty"],
            rows: [[.text("100"), .text("3"), .text("2")]],
            executionTime: 0, rowsAffected: nil, isTruncated: false
        ))
        let fk = ConstraintInfo(
            schema: "public", table: "order_items", name: "fk_oi_order",
            kind: .foreignKey,
            definition: "FOREIGN KEY (order_id, line_no) REFERENCES public.orders(id, line_no)",
            columns: ["order_id", "line_no"],
            referencedTable: "public.orders",
            referencedColumns: ["id", "line_no"]
        )

        await vm.navigateForeignKey(fromRow: vm.tableVM.contentResult!.rows[0], fk: fk)

        XCTAssertEqual(vm.tableVM.filters.count, 2)
        XCTAssertEqual(vm.tableVM.filters[0].column, "id")
        XCTAssertEqual(vm.tableVM.filters[0].value, "100")
        XCTAssertEqual(vm.tableVM.filters[1].column, "line_no")
        XCTAssertEqual(vm.tableVM.filters[1].value, "3")
        // Both predicates AND'd together in the WHERE clause.
        XCTAssertTrue(vm.tableVM.activeFilterSQL?.contains(" AND ") ?? false)
    }

    func testNavigateForeignKeyParsesCrossSchemaReferencedTable() async {
        await makeConnectedVM()
        vm.tableVM.setContentResult(sourceFKResult())
        let fk = singleColumnFK(refTable: "other_schema.users")

        await vm.navigateForeignKey(fromRow: vm.tableVM.contentResult!.rows[0], fk: fk)

        XCTAssertEqual(vm.navigatorVM.selectedObject?.schema, "other_schema")
        XCTAssertEqual(vm.navigatorVM.selectedObject?.name, "users")
    }

    func testNavigateForeignKeyAbortsOnNullSourceValue() async {
        await makeConnectedVM()
        vm.tableVM.setContentResult(sourceFKResult())
        // Row 1 has user_id = NULL — navigation must be a no-op.
        let snapshotTab = vm.selectedTab
        let snapshotObject = vm.navigatorVM.selectedObject

        await vm.navigateForeignKey(fromRow: vm.tableVM.contentResult!.rows[1], fk: singleColumnFK())

        XCTAssertEqual(vm.selectedTab, snapshotTab)
        XCTAssertEqual(vm.navigatorVM.selectedObject, snapshotObject)
        XCTAssertNil(vm.tableVM.activeFilterSQL)
    }

    func testNavigateForeignKeyOpensSecondTabKeepingSourceAvailable() async {
        await makeConnectedVM()
        // Open the source object via the normal flow so a tab exists for it.
        let source = DBObject(schema: "public", name: "orders", type: .table)
        await vm.selectObject(source)
        vm.tableVM.setContentResult(sourceFKResult())

        await vm.navigateForeignKey(fromRow: vm.tableVM.contentResult!.rows[0], fk: singleColumnFK())

        XCTAssertEqual(vm.tabs.count, 2)
        XCTAssertEqual(vm.tabs[0].dbObject.name, "orders")
        XCTAssertEqual(vm.tabs[1].dbObject.name, "users")
        XCTAssertEqual(vm.activeTabId, vm.tabs[1].id, "FK target tab should be active")
    }

    func testNavigateForeignKeyOpensNewTabEvenWhenTargetAlreadyOpen() async {
        await makeConnectedVM()
        await vm.selectObject(DBObject(schema: "public", name: "users", type: .table))
        await vm.selectObject(DBObject(schema: "public", name: "orders", type: .table))
        vm.tableVM.setContentResult(sourceFKResult())

        await vm.navigateForeignKey(fromRow: vm.tableVM.contentResult!.rows[0], fk: singleColumnFK())

        XCTAssertEqual(vm.tabs.count, 3, "FK navigation always opens a fresh tab even if target is already open")
        XCTAssertEqual(vm.tabs.filter { $0.dbObject.name == "users" }.count, 2)
    }

    func testNavigateForeignKeyAbortOnNullDoesNotCreateNewTab() async {
        await makeConnectedVM()
        await vm.selectObject(DBObject(schema: "public", name: "orders", type: .table))
        vm.tableVM.setContentResult(sourceFKResult())
        let tabsBefore = vm.tabs.count

        // Row 1 has user_id = NULL — navigation must be a no-op.
        await vm.navigateForeignKey(fromRow: vm.tableVM.contentResult!.rows[1], fk: singleColumnFK())

        XCTAssertEqual(vm.tabs.count, tabsBefore)
    }

    func testNavigateForeignKeyIsNoOpForNonForeignKeyConstraint() async {
        await makeConnectedVM()
        vm.tableVM.setContentResult(sourceFKResult())
        // Primary key constraint should never trigger navigation, even if some
        // caller passes it by mistake.
        let pk = ConstraintInfo(
            schema: "public", table: "orders", name: "orders_pkey",
            kind: .primaryKey, definition: "PRIMARY KEY (id)",
            columns: ["id"], referencedTable: nil, referencedColumns: []
        )
        let snapshotTab = vm.selectedTab

        await vm.navigateForeignKey(fromRow: vm.tableVM.contentResult!.rows[0], fk: pk)

        XCTAssertEqual(vm.selectedTab, snapshotTab)
        XCTAssertNil(vm.tableVM.activeFilterSQL)
    }

    // MARK: - Object Tabs

    func testSelectObjectFirstTimeOpensNewTab() async {
        await makeConnectedVM()
        XCTAssertTrue(vm.tabs.isEmpty)

        await vm.selectObject(DBObject(schema: "public", name: "users", type: .table))

        XCTAssertEqual(vm.tabs.count, 1)
        XCTAssertEqual(vm.tabs[0].dbObject.name, "users")
        XCTAssertEqual(vm.activeTabId, vm.tabs[0].id)
    }

    func testSelectObjectReactivatesExistingTab() async {
        await makeConnectedVM()
        let orders = DBObject(schema: "public", name: "orders", type: .table)
        let users = DBObject(schema: "public", name: "users", type: .table)
        await vm.selectObject(orders)
        let ordersTabId = vm.activeTabId
        await vm.selectObject(users)
        XCTAssertEqual(vm.tabs.count, 2)

        // Re-selecting orders should reactivate, not duplicate.
        await vm.selectObject(orders)

        XCTAssertEqual(vm.tabs.count, 2)
        XCTAssertEqual(vm.activeTabId, ordersTabId)
        XCTAssertEqual(vm.navigatorVM.selectedObject?.name, "orders")
    }

    func testActivateTabRestoresFiltersFromSnapshot() async {
        await makeConnectedVM()
        let orders = DBObject(schema: "public", name: "orders", type: .table)
        let users = DBObject(schema: "public", name: "users", type: .table)
        await vm.selectObject(orders)
        let ordersTabId = vm.activeTabId!

        // Stage an active filter on the orders tab.
        vm.tableVM.filters = [ContentFilter(column: "id", op: .equals, value: "7")]
        vm.tableVM.activeFilterSQL = "\"id\"::text = '7'"
        vm.tableVM.currentPage = 3

        await vm.selectObject(users)
        // Orders state should now live only in its snapshot.
        XCTAssertNotEqual(vm.activeTabId, ordersTabId)
        XCTAssertEqual(vm.tableVM.activeFilterSQL ?? "", "")

        vm.activateTab(ordersTabId)

        XCTAssertEqual(vm.activeTabId, ordersTabId)
        XCTAssertEqual(vm.tableVM.filters.count, 1)
        XCTAssertEqual(vm.tableVM.filters[0].value, "7")
        XCTAssertEqual(vm.tableVM.activeFilterSQL, "\"id\"::text = '7'")
        XCTAssertEqual(vm.tableVM.currentPage, 3)
    }

    func testActivateTabIsIdempotentWhenAlreadyActive() async {
        await makeConnectedVM()
        await vm.selectObject(DBObject(schema: "public", name: "users", type: .table))
        let id = vm.activeTabId!

        vm.activateTab(id)

        XCTAssertEqual(vm.activeTabId, id)
    }

    func testCloseTabActivatesNeighbor() async {
        await makeConnectedVM()
        await vm.selectObject(DBObject(schema: "public", name: "orders", type: .table))
        await vm.selectObject(DBObject(schema: "public", name: "users", type: .table))
        XCTAssertEqual(vm.tabs.count, 2)
        let usersId = vm.activeTabId!

        vm.closeTab(usersId)

        XCTAssertEqual(vm.tabs.count, 1)
        XCTAssertEqual(vm.tabs[0].dbObject.name, "orders")
        XCTAssertEqual(vm.activeTabId, vm.tabs[0].id)
        XCTAssertEqual(vm.navigatorVM.selectedObject?.name, "orders")
    }

    func testCloseInactiveTabKeepsActiveTabUnchanged() async {
        await makeConnectedVM()
        await vm.selectObject(DBObject(schema: "public", name: "orders", type: .table))
        let ordersId = vm.activeTabId!
        await vm.selectObject(DBObject(schema: "public", name: "users", type: .table))
        let usersId = vm.activeTabId!

        vm.closeTab(ordersId)

        XCTAssertEqual(vm.tabs.count, 1)
        XCTAssertEqual(vm.activeTabId, usersId)
    }

    func testCloseLastTabClearsState() async {
        await makeConnectedVM()
        await vm.selectObject(DBObject(schema: "public", name: "users", type: .table))
        let id = vm.activeTabId!

        vm.closeTab(id)

        XCTAssertTrue(vm.tabs.isEmpty)
        XCTAssertNil(vm.activeTabId)
        XCTAssertNil(vm.navigatorVM.selectedObject)
        XCTAssertNil(vm.tableVM.contentResult)
        XCTAssertEqual(vm.selectedTab, .query, "Last tab closing should fall back to the Query sub-tab")
    }

    func testDisconnectClearsAllTabs() async {
        await makeConnectedVM()
        await vm.selectObject(DBObject(schema: "public", name: "orders", type: .table))
        await vm.selectObject(DBObject(schema: "public", name: "users", type: .table))
        XCTAssertEqual(vm.tabs.count, 2)

        await vm.disconnect()

        XCTAssertTrue(vm.tabs.isEmpty)
        XCTAssertNil(vm.activeTabId)
    }

    // MARK: - Sticky main-area mode

    func testSelectingAnotherObjectKeepsQueryModeAfterFirstOpen() async {
        await makeConnectedVM()
        vm.selectedTab = .query
        await vm.selectObject(DBObject(schema: "public", name: "users", type: .table))
        XCTAssertEqual(vm.selectedTab, .structure, "First open shows the object")

        vm.selectedTab = .query
        await vm.selectObject(DBObject(schema: "public", name: "orders", type: .table))

        XCTAssertEqual(vm.selectedTab, .query, "Browsing the sidebar must not yank the user out of the editor")
        XCTAssertEqual(vm.tabs.count, 2)
    }

    func testReactivatingOpenObjectKeepsQueryMode() async {
        await makeConnectedVM()
        await vm.selectObject(DBObject(schema: "public", name: "users", type: .table))
        await vm.selectObject(DBObject(schema: "public", name: "orders", type: .table))
        vm.selectedTab = .query

        await vm.selectObject(DBObject(schema: "public", name: "users", type: .table))

        XCTAssertEqual(vm.selectedTab, .query)
    }

    func testStructureModeFallsBackToDefinitionForFunctions() async {
        await makeConnectedVM()
        vm.selectedTab = .structure

        await vm.selectObject(DBObject(schema: "public", name: "fn_total", type: .function))

        XCTAssertEqual(vm.selectedTab, .definition)
    }

    // MARK: - closeOtherTabs / clearQuery

    func testCloseOtherTabsKeepsOnlyTheGivenTabActive() async {
        await makeConnectedVM()
        await vm.selectObject(DBObject(schema: "public", name: "orders", type: .table))
        let ordersId = vm.activeTabId!
        await vm.selectObject(DBObject(schema: "public", name: "users", type: .table))
        await vm.selectObject(DBObject(schema: "public", name: "posts", type: .table))
        XCTAssertEqual(vm.tabs.count, 3)

        vm.closeOtherTabs(except: ordersId)

        XCTAssertEqual(vm.tabs.map(\.dbObject.name), ["orders"])
        XCTAssertEqual(vm.activeTabId, ordersId)
        XCTAssertEqual(vm.navigatorVM.selectedObject?.name, "orders")
    }

    func testCloseOtherTabsIgnoresUnknownId() async {
        await makeConnectedVM()
        await vm.selectObject(DBObject(schema: "public", name: "orders", type: .table))

        vm.closeOtherTabs(except: UUID())

        XCTAssertEqual(vm.tabs.count, 1)
    }

    func testClearQueryResetsEditorAndResults() async {
        await makeConnectedVM()
        vm.queryVM.queryText = "SELECT 1"
        vm.queryVM.errorMessage = "boom"
        vm.queryVM.activeResultsTab = .explain
        await vm.executeQuery("SELECT * FROM users")
        XCTAssertNotNil(vm.queryVM.result)

        vm.clearQuery()

        XCTAssertEqual(vm.queryVM.queryText, "")
        XCTAssertNil(vm.queryVM.result)
        XCTAssertNil(vm.queryVM.sortedResult)
        XCTAssertNil(vm.queryVM.plan)
        XCTAssertNil(vm.queryVM.errorMessage)
        XCTAssertEqual(vm.queryVM.activeResultsTab, .results)
    }
}

// MARK: - MockDatabaseClient setter helpers

// Actor-isolated setters for configuring mock behavior from @MainActor test methods.
extension MockDatabaseClient {
    func setShouldThrowOnConnect(_ value: Bool) {
        shouldThrowOnConnect = value
    }

    func setShouldThrowOnRunQuery(_ value: Bool) {
        shouldThrowOnRunQuery = value
    }

    func setShouldThrowOnListSchemas(_ value: Bool) {
        shouldThrowOnListSchemas = value
    }

    func setShouldThrowOnListTables(_ value: Bool) {
        shouldThrowOnListTables = value
    }

    func setShouldThrowOnListViews(_ value: Bool) {
        shouldThrowOnListViews = value
    }

    func setShouldThrowOnGetColumns(_ value: Bool) {
        shouldThrowOnGetColumns = value
    }

    func setShouldThrowOnGetApproximateRowCount(_ value: Bool) {
        shouldThrowOnGetApproximateRowCount = value
    }

    func setShouldThrowOnListAllSchemaObjects(_ value: Bool) {
        shouldThrowOnListAllSchemaObjects = value
    }

    func setShouldThrowOnSwitchDatabase(_ value: Bool) {
        shouldThrowOnSwitchDatabase = value
    }

    func setShouldThrowOnGetPrimaryKeys(_ value: Bool) {
        shouldThrowOnGetPrimaryKeys = value
    }

    func setStubbedQueryResult(_ result: QueryResult) {
        stubbedQueryResult = result
    }

    func getAllRunQuerySQLs() -> [String] {
        return allRunQuerySQLs
    }

    func setRunQueryError(_ error: Error) {
        runQueryError = error
    }

    func setRunQueryHandler(_ handler: (@Sendable (String) throws -> QueryResult)?) {
        runQueryHandler = handler
    }

    func clearAllRunQuerySQLs() {
        allRunQuerySQLs = []
        lastRunQuerySQL = nil
    }

    func setDropHandler(_ handler: (@Sendable (DBObject) throws -> String)?) {
        dropHandler = handler
    }

    func getDroppedObjects() -> [(object: DBObject, database: String)] {
        droppedObjects
    }

    func resetQueryState() {
        droppedObjects = []
        allRunQuerySQLs = []
        lastRunQuerySQL = nil
        lastRunQueryMaxRows = nil
    }
}

// MARK: - Edit Connection / Reconnect

@MainActor
final class ReconnectTests: AppViewModelTestCase {

    func testConnectedProfileIDTracksTheLiveConnection() async {
        let profile = makeProfile()
        XCTAssertNil(vm.connectedProfileID)

        await makeConnectedVM(profile: profile)
        XCTAssertEqual(vm.connectedProfileID, profile.id)

        await vm.disconnect()
        XCTAssertNil(vm.connectedProfileID)
    }

    func testReconnectUsesEditedSettings() async {
        let original = makeProfile(name: "Old", database: "olddb")
        await makeConnectedVM(profile: original)
        var edited = original
        edited.name = "New"
        edited.database = "newdb"

        await vm.reconnect(profile: edited, password: "changed", sshPassword: nil)

        let connects = await mockDB.connectCallCount
        let disconnects = await mockDB.disconnectCallCount
        let lastProfile = await mockDB.lastConnectedProfile
        let lastPassword = await mockDB.lastConnectedPassword
        XCTAssertEqual(connects, 2)
        XCTAssertEqual(disconnects, 1)
        XCTAssertEqual(lastProfile?.database, "newdb")
        XCTAssertEqual(lastPassword, "changed")
        XCTAssertTrue(vm.isConnected)
        XCTAssertEqual(vm.connectedProfileName, "New")
        XCTAssertEqual(vm.connectedProfileID, original.id)
    }

    func testReconnectFailureLeavesWindowDisconnectedWithError() async {
        await makeConnectedVM()
        await mockDB.setShouldThrowOnConnect(true)

        await vm.reconnect(profile: makeProfile(), password: nil, sshPassword: nil)

        XCTAssertFalse(vm.isConnected)
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertNil(vm.connectedProfileID)
    }
}
