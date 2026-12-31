import Foundation
import Logging
import NIOSSL
import OSLog
import PostgresNIO

/// SQL expressions that render an overloadable object's navigator name from
/// pg_catalog. The navigator listing, the Definition lookup, and the DROP
/// lookup must all use the same expression so a name round-trips to exactly
/// one catalog row. They expect `pg_proc p` / `pg_operator o` in scope.
///
/// `format_type` and `oidvectortypes` omit the schema of any type visible on
/// the session's `search_path`, so these must only be evaluated inside
/// `DatabaseClient.withCatalogSession`, which pins the path: built-in types
/// render bare (`integer`) and every other type schema-qualified (`app.mood`).
enum CatalogSignature {
    /// IN-argument types — the form regprocedure and DROP FUNCTION accept.
    static let routineArgs = "oidvectortypes(p.proargtypes)"

    /// `my_func(integer, app.mood)`.
    static let routine = "p.proname || '(' || \(routineArgs) || ')'"

    /// Operand types, with `NONE` for the missing side of a prefix (or,
    /// before PG 14, postfix) operator.
    static let operatorLeft = "COALESCE(format_type(NULLIF(o.oprleft, 0), NULL), 'NONE')"
    static let operatorRight = "COALESCE(format_type(NULLIF(o.oprright, 0), NULL), 'NONE')"

    /// `===(integer, integer)`.
    static let `operator` = "o.oprname || '(' || \(operatorLeft) || ', ' || \(operatorRight) || ')'"
}

/// Protocol for database operations, enabling test mocking.
protocol PostgresClientProtocol: Sendable {
    func connect(profile: ConnectionProfile, password: String?, sshPassword: String?) async throws
    func disconnect() async
    var isConnected: Bool { get async }
    /// The effective host/port of the live connection — the loopback forwarding
    /// port for SSH-tunneled profiles, the direct endpoint otherwise. Used by
    /// external tools (pg_dump/psql). `nil` when not connected.
    func currentEndpoint() async -> PGConnectionEndpoint?
    func runQuery(_ sql: String, maxRows: Int, timeout: TimeInterval) async throws -> QueryResult
    /// Runs exactly one statement inside a `READ ONLY` transaction that is
    /// always rolled back. Rejects scripts, transaction control, COPY and
    /// session commands (see `ReadOnlySQLGuard`). Used by the MCP server.
    func runReadOnlyQuery(_ sql: String, maxRows: Int, timeout: TimeInterval) async throws -> QueryResult
    func explainQuery(_ sql: String, analyze: Bool, buffers: Bool, timeout: TimeInterval) async throws -> QueryPlan
    func listSchemas() async throws -> [String]
    func listTables(schema: String) async throws -> [DBObject]
    func listViews(schema: String) async throws -> [DBObject]
    func listMaterializedViews(schema: String) async throws -> [DBObject]
    func listFunctions(schema: String) async throws -> [DBObject]
    func listSequences(schema: String) async throws -> [DBObject]
    func listTypes(schema: String) async throws -> [DBObject]
    func listAllSchemaObjects(schema: String) async throws -> SchemaObjects
    func getColumns(schema: String, table: String) async throws -> [ColumnInfo]
    func getPrimaryKeys(schema: String, table: String) async throws -> [String]
    func getApproximateRowCount(schema: String, table: String) async throws -> Int64
    func invalidateCache() async
    func listDatabases() async throws -> [String]
    func switchDatabase(to database: String, profile: ConnectionProfile, password: String?, sshPassword: String?) async throws
    func getObjectDDL(schema: String, name: String, type: DBObjectType) async throws -> String
    /// Drops a navigator object with CASCADE, refusing if the live connection
    /// is no longer on `database`. Overloadable objects (functions, procedures,
    /// aggregates, operators) are resolved to exactly one catalog entry in the
    /// same transaction. Returns the executed DROP statement.
    func drop(_ object: DBObject, inDatabase database: String, timeout: TimeInterval) async throws -> String
    func getFunctionMetadata(schema: String, name: String) async throws -> FunctionMetadata
    // Per-table metadata
    func listIndexes(schema: String, table: String) async throws -> [IndexInfo]
    func listConstraints(schema: String, table: String) async throws -> [ConstraintInfo]
    func listTriggers(schema: String, table: String) async throws -> [TriggerInfo]
    func listPartitions(schema: String, table: String) async throws -> [DBObject]
    /// Every foreign-key constraint in a schema, in one query. Used to draw ERD
    /// relationships without N per-table `listConstraints` round trips.
    func listForeignKeys(schema: String) async throws -> [ConstraintInfo]
    // Database-wide metadata
    func listExtensions() async throws -> [ExtensionInfo]
    func listAvailableExtensions() async throws -> [ExtensionInfo]
    func listRoles() async throws -> [RoleInfo]
}

/// What `DatabaseClient` dials for one connection attempt.
private struct ConnectionEndpointConfig: Sendable {
    let host: String
    let port: Int
    let username: String
    let password: String?
    let database: String
}

/// The sole component that communicates with PostgreSQL via PostgresNIO.
actor DatabaseClient: PostgresClientProtocol {
    private var client: PostgresClient?
    private var runTask: Task<Void, Never>?
    private let sshTunnel = SSHTunnelService()

    /// The host/port the live `PostgresClient` is dialing. Set whenever a client
    /// is established (connect or database switch) and cleared on disconnect, so
    /// external tools can reach the same endpoint — including the SSH tunnel's
    /// loopback port.
    private var resolvedEndpoint: PGConnectionEndpoint?

    // Introspection caches. Bounded LRU so a long session browsing many tables
    // can't accumulate unbounded ColumnInfo / DBObject arrays — the per-entry
    // payload is small individually but adds up over hundreds of visited
    // tables and competes with the active result set for memory.
    private var cachedServerVersion: Int?
    private var cachedSchemas: [String]?
    private var cachedTables = BoundedLRU<String, [DBObject]>(capacity: 64)
    private var cachedViews = BoundedLRU<String, [DBObject]>(capacity: 64)
    private var cachedMatViews = BoundedLRU<String, [DBObject]>(capacity: 64)
    private var cachedFunctions = BoundedLRU<String, [DBObject]>(capacity: 64)
    private var cachedSequences = BoundedLRU<String, [DBObject]>(capacity: 64)
    private var cachedTypes = BoundedLRU<String, [DBObject]>(capacity: 64)
    private var cachedColumns = BoundedLRU<String, [ColumnInfo]>(capacity: 128)
    private var cachedPrimaryKeys = BoundedLRU<String, [String]>(capacity: 128)

    var isConnected: Bool {
        client != nil
    }

    func connect(profile: ConnectionProfile, password: String?, sshPassword: String? = nil) async throws {
        await disconnect()

        let (host, port) = try await resolveConnectionEndpoint(profile: profile, sshPassword: sshPassword)
        try await establishClient(
            host: host, port: port,
            username: profile.username, password: password,
            database: profile.database, ssl: profile.sslSettings,
            tlsServerName: Self.tlsServerName(for: profile),
            displayEndpoint: "\(profile.host):\(profile.port)",
            cleanupOnFailure: { [weak self] in await self?.disconnect() }
        )

        Log.db.info("Connected to \(profile.host, privacy: .public):\(profile.port)/\(profile.database, privacy: .public)")
    }

    /// Returns the effective (host, port) the PostgreSQL client should dial.
    /// "localhost" is forced to 127.0.0.1 to dodge IPv6 "connection refused"
    /// noise; when an SSH tunnel is requested, starts it and returns the
    /// loopback port to use instead of the remote endpoint.
    private func resolveConnectionEndpoint(profile: ConnectionProfile, sshPassword: String?) async throws -> (host: String, port: Int) {
        if profile.useSSHTunnel {
            let localPort = try await sshTunnel.start(
                sshHost: profile.sshHost,
                sshPort: profile.sshPort,
                sshUser: profile.sshUser,
                sshAuthMethod: profile.sshAuthMethod,
                sshKeyPath: profile.sshKeyPath,
                sshPassword: sshPassword,
                remoteHost: profile.host,
                remotePort: profile.port
            )
            return ("127.0.0.1", Int(localPort))
        }
        let effectiveHost = profile.host.lowercased() == "localhost" ? "127.0.0.1" : profile.host
        return (effectiveHost, profile.port)
    }

    /// Opens the connection and makes the resulting `PostgresClient` the live
    /// one. On failure, runs the caller-supplied cleanup (`disconnect` for
    /// `connect`, a narrower teardown for `switchDatabase` that preserves the
    /// SSH tunnel) and throws a message naming the cause.
    ///
    /// Like libpq's `sslmode=prefer`, a `.prefer` attempt whose SSL handshake
    /// fails is retried once without SSL.
    private func establishClient(
        host: String,
        port: Int,
        username: String,
        password: String?,
        database: String,
        ssl: SSLSettings,
        tlsServerName: String?,
        displayEndpoint: String,
        cleanupOnFailure: () async -> Void
    ) async throws {
        let endpoint = ConnectionEndpointConfig(
            host: host, port: port, username: username, password: password, database: database
        )
        var failure: ConnectionFailure
        do {
            try await startClient(endpoint, ssl: ssl, tlsServerName: tlsServerName)
            return
        } catch {
            await teardownPostgresClient()
            if Task.isCancelled {
                await cleanupOnFailure()
                throw CancellationError()
            }
            failure = Self.failure(from: error)
        }

        if ssl.mode == .prefer, failure.allowsPlaintextRetry {
            Log.db.info("SSL attempt failed under Prefer; retrying \(host, privacy: .public):\(port) without SSL")
            do {
                try await startClient(endpoint, ssl: SSLSettings(mode: .off), tlsServerName: nil)
                return
            } catch {
                await teardownPostgresClient()
                failure = Self.failure(from: error)
            }
        }

        await cleanupOnFailure()
        throw AppError.connectionFailed(failure.message(sslMode: ssl.mode, endpoint: displayEndpoint))
    }

    /// Checks `endpoint` with a single connection, then starts a pooled
    /// client for it and verifies that with `SELECT 1`.
    ///
    /// The single connection comes first because `PostgresClient` retries a
    /// failing connect with backoff for about a minute and then reports only
    /// a generic pool error ("connection creation circuit breaker tripped");
    /// a lone `PostgresConnection` fails at once with the actual cause.
    private func startClient(_ endpoint: ConnectionEndpointConfig, ssl: SSLSettings, tlsServerName: String?) async throws {
        try Task.checkCancellation()
        var probeConfiguration = PostgresConnection.Configuration(
            host: endpoint.host, port: endpoint.port,
            username: endpoint.username, password: endpoint.password,
            database: endpoint.database,
            tls: try Self.makeConnectionTLS(for: ssl)
        )
        probeConfiguration.options.tlsServerName = tlsServerName
        let probe = try await PostgresConnection.connect(
            configuration: probeConfiguration,
            id: 0,
            logger: Logger(label: "SequelPG.connection-check", factory: { _ in SwiftLogNoOpLogHandler() })
        )
        try? await probe.close()
        try Task.checkCancellation()

        var config = PostgresClient.Configuration(
            host: endpoint.host, port: endpoint.port,
            username: endpoint.username, password: endpoint.password,
            database: endpoint.database,
            tls: Self.makeTLS(for: ssl)
        )
        config.options.tlsServerName = tlsServerName

        let newClient = PostgresClient(configuration: config)
        self.client = newClient

        runTask = Task { await newClient.run() }

        let rows = try await newClient.query("SELECT 1 AS ok")
        for try await _ in rows {}

        resolvedEndpoint = PGConnectionEndpoint(host: endpoint.host, port: endpoint.port)
    }

    private static func failure(from error: Error) -> ConnectionFailure {
        if let error = error as? PSQLError {
            return classify(error)
        }
        if error is NIOSSLError {
            // Building the TLS context failed before any network traffic:
            // the only per-profile input is the CA certificate file.
            return .other("Could not load the CA certificate file. Choose a PEM file with the server's CA certificate.")
        }
        return .other(error.localizedDescription)
    }

    private static func classify(_ error: PSQLError) -> ConnectionFailure {
        if error.code == .sslUnsupported {
            return .sslUnsupported
        }
        if let serverInfo = error.serverInfo, let message = serverInfo[.message] {
            return .server(message: message, sqlState: serverInfo[.sqlState])
        }
        if let underlying = error.underlying {
            let detail = String(describing: underlying)
            if underlying is NIOSSLError || underlying is NIOSSLExtraError {
                if detail.contains("CERTIFICATE_VERIFY_FAILED") || underlying is NIOSSLExtraError {
                    return .certificateRejected(Self.tlsDetail(detail))
                }
                return .tlsHandshakeFailed(Self.tlsDetail(detail))
            }
            if underlying is NIOConnectionError || underlying is IOError || underlying is ChannelError {
                return .unreachable(Self.socketDetail(detail))
            }
            return .other(detail)
        }
        return .other(String(describing: error.code))
    }

    /// "…error:1000007d:SSL routines:OPENSSL_internal:CERTIFICATE_VERIFY_FAILED at …"
    /// → "CERTIFICATE_VERIFY_FAILED".
    private static func tlsDetail(_ detail: String) -> String {
        if let range = detail.range(of: #"OPENSSL_internal:([A-Z_]+)"#, options: .regularExpression) {
            return String(detail[range].dropFirst("OPENSSL_internal:".count))
        }
        return detail
    }

    /// "…error: connection reset (error set): Connection refused) (errno: 61))"
    /// → "Connection refused". Other errors (e.g. "Connect timeout (10 s)")
    /// are returned unchanged.
    private static func socketDetail(_ detail: String) -> String {
        if let range = detail.range(of: #"\): ([^)(]+)\)"#, options: .regularExpression) {
            return String(detail[range].dropFirst(3).dropLast())
        }
        return detail
    }

    func currentEndpoint() async -> PGConnectionEndpoint? {
        client == nil ? nil : resolvedEndpoint
    }

    /// Build the pool's TLS configuration for the given SSL settings.
    private static func makeTLS(for ssl: SSLSettings) -> PostgresClient.Configuration.TLS {
        guard let tlsConfiguration = tlsConfiguration(for: ssl) else { return .disable }
        return ssl.mode == .prefer ? .prefer(tlsConfiguration) : .require(tlsConfiguration)
    }

    /// The same settings for a single `PostgresConnection`.
    private static func makeConnectionTLS(for ssl: SSLSettings) throws -> PostgresConnection.Configuration.TLS {
        guard let tlsConfiguration = tlsConfiguration(for: ssl) else { return .disable }
        let context = try NIOSSLContext(configuration: tlsConfiguration)
        return ssl.mode == .prefer ? .prefer(context) : .require(context)
    }

    /// The certificate-verification policy behind the SSL settings; `nil` for
    /// `.off`. Shared by the pool and the connection check so both always
    /// negotiate identically.
    ///
    /// Prefer/Require verify the full chain and host name unless the profile
    /// opts out ("Don't verify server certificate"), Verify CA skips only the
    /// host name, Verify Full checks both. A profile CA file replaces the
    /// system trust store.
    static func tlsConfiguration(for ssl: SSLSettings) -> TLSConfiguration? {
        var c = TLSConfiguration.makeClientConfiguration()
        switch ssl.mode {
        case .off:
            return nil
        case .prefer, .require:
            c.certificateVerification = ssl.skipVerification ? .none : .fullVerification
        case .verifyCa:
            c.certificateVerification = .noHostnameVerification
        case .verifyFull:
            c.certificateVerification = .fullVerification
        }
        if ssl.verifiesCertificate, let path = ssl.rootCertificatePath {
            c.trustRoots = .file(path)
        }
        return c
    }

    /// The name the server certificate must match (and SNI). A tunnel dials
    /// 127.0.0.1, so the profile's real host is named explicitly; IP
    /// addresses are not valid SNI and are left to the driver.
    static func tlsServerName(for profile: ConnectionProfile) -> String? {
        let host = profile.host.trimmingCharacters(in: .whitespaces)
        guard profile.useSSHTunnel, !host.isEmpty else { return nil }
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1 { return nil }
        return host
    }

    func disconnect() async {
        runTask?.cancel()
        runTask = nil
        client = nil
        resolvedEndpoint = nil
        await sshTunnel.stop()
        await invalidateCache()
        Log.db.info("Disconnected")
    }

    func invalidateCache() async {
        cachedServerVersion = nil
        cachedSchemas = nil
        cachedTables.removeAll()
        cachedViews.removeAll()
        cachedMatViews.removeAll()
        cachedFunctions.removeAll()
        cachedSequences.removeAll()
        cachedTypes.removeAll()
        cachedColumns.removeAll()
        cachedPrimaryKeys.removeAll()
    }

    func runQuery(
        _ sql: String,
        maxRows: Int = 2000,
        timeout: TimeInterval = 10.0
    ) async throws -> QueryResult {
        let statements = SQLStatementSplitter.split(sql)
        guard !statements.isEmpty else {
            throw AppError.queryFailed("There is no SQL statement to run.")
        }
        return try await execute(statements, maxRows: maxRows, timeout: timeout, truncateCells: true)
    }

    func runReadOnlyQuery(_ sql: String, maxRows: Int, timeout: TimeInterval) async throws -> QueryResult {
        let statement = try ReadOnlySQLGuard.validate(sql)
        guard let client else { throw AppError.notConnected }
        let start = CFAbsoluteTimeGetCurrent()
        do {
            return try await withThrowingTaskGroup(of: QueryResult.self) { group in
                group.addTask {
                    try await Self.runReadOnly(statement, maxRows: maxRows, timeout: timeout, start: start,
                                               client: client)
                }
                // Client-side backstop in case the server never answers; the
                // server-side statement_timeout normally fires first.
                if timeout > 0 {
                    group.addTask {
                        try await Task.sleep(nanoseconds: UInt64((timeout + 5) * 1_000_000_000))
                        throw AppError.queryTimeout
                    }
                }
                defer { group.cancelAll() }
                guard let winner = try await group.next() else { throw AppError.queryTimeout }
                return winner
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw mapQueryError(error, from: client)
        }
    }

    private static func runReadOnly(
        _ statement: String,
        maxRows: Int,
        timeout: TimeInterval,
        start: CFAbsoluteTime,
        client: PostgresClient
    ) async throws -> QueryResult {
        try await client.withConnection { connection in
            do {
                try await connection.query("BEGIN READ ONLY", logger: connection.logger)
                // Transaction-scoped, so it can't outlive this call on the
                // pooled connection.
                if timeout > 0 {
                    try await connection.query(
                        PostgresQuery(unsafeSQL: "SET LOCAL statement_timeout = \(Int(timeout * 1000))"),
                        logger: connection.logger
                    )
                }
                let result = try await runQueryOnConnection(
                    [statement],
                    maxRows: maxRows,
                    timeout: 0,
                    truncateCells: true,
                    start: start,
                    connection: connection,
                    cancelBackend: { pid in cancelBackend(pid, using: client) }
                )
                await endReadOnlyTransaction(connection)
                return result
            } catch {
                await endReadOnlyTransaction(connection)
                throw error
            }
        }
    }

    /// Rolls back and releases session-level advisory locks the statement
    /// may have taken (they survive ROLLBACK), or closes the connection so
    /// the pool discards it.
    ///
    /// A cancelled call may have a `pg_cancel_backend` for this backend still
    /// in flight; back in the pool, it could cancel the next caller's
    /// statement. A failed cleanup would leave the connection inside the
    /// transaction or holding locks. Either way it must not be reused.
    private static func endReadOnlyTransaction(_ connection: PostgresConnection) async {
        guard !connection.isClosed else { return }
        if !Task.isCancelled, await runCleanup("ROLLBACK", on: connection),
           await runCleanup("SELECT pg_advisory_unlock_all()", on: connection)
        {
            return
        }
        do {
            try await connection.close()
        } catch {
            Log.db.error("Closing a connection failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Runs a cleanup statement even when the calling task is cancelled: the
    /// future-based query is not cancellation-aware. Returns whether it worked.
    private static func runCleanup(_ sql: String, on connection: PostgresConnection) async -> Bool {
        let future: EventLoopFuture<PostgresQueryResult> = connection.query(
            PostgresQuery(unsafeSQL: sql),
            logger: connection.logger
        )
        do {
            _ = try await result(of: future, unlessClosed: connection)
            return true
        } catch {
            Log.db.error("\(sql, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// Shared executor behind `runQuery` and `explainQuery`. Runs `statements`
    /// in order on one connection and returns the last one's result.
    /// `truncateCells` applies the 10 000-character display cap to every text
    /// cell; EXPLAIN output must be read whole or its JSON can't be parsed.
    private func execute(
        _ statements: [String],
        maxRows: Int,
        timeout: TimeInterval,
        truncateCells: Bool
    ) async throws -> QueryResult {
        guard let client else {
            throw AppError.notConnected
        }

        let start = CFAbsoluteTimeGetCurrent()

        do {
            // Lease one pool connection for the whole SET → query → RESET
            // sequence. `statement_timeout` is session-level state: issued via
            // the pooled `client.query` it could land on a *different*
            // connection than the query it's meant to guard.
            return try await client.withConnection { connection in
                try await Self.runQueryOnConnection(
                    statements,
                    maxRows: maxRows,
                    timeout: timeout,
                    truncateCells: truncateCells,
                    start: start,
                    connection: connection,
                    cancelBackend: { pid in Self.cancelBackend(pid, using: client) }
                )
            }
        } catch {
            // Stop cancels the statement on the server, which then fails with
            // "canceling statement due to user request" — report the Stop.
            if Task.isCancelled { throw CancellationError() }
            throw mapQueryError(error, from: client)
        }
    }

    /// Asks the server to cancel whatever backend `pid` is running, over
    /// another pool connection. The leased connection is busy waiting for
    /// its result, so this is the only way to make Stop take effect.
    private static func cancelBackend(_ pid: Int32, using client: PostgresClient) {
        Task.detached {
            do {
                let rows = try await client.query("SELECT pg_cancel_backend(\(pid))")
                for try await _ in rows {}
            } catch {
                Log.db.error("Cancel request failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Translates a driver error into the `AppError` shown to the user, and
    /// drops the client when the error means the connection is gone — unless
    /// a database switch has already replaced `failedClient` with a new one.
    private func mapQueryError(_ error: Error, from failedClient: PostgresClient) -> Error {
        switch error {
        case let error as AppError:
            return error
        case is ConnectionClosed:
            if client === failedClient {
                client = nil
                runTask?.cancel()
                runTask = nil
            }
            return AppError.connectionFailed("Connection lost: the server closed the connection.")
        case is CancellationError:
            // Surface user-initiated cancellation as-is so callers can tell
            // it apart from a real failure.
            return CancellationError()
        case let error as PSQLError:
            let sqlState = error.serverInfo?[.sqlState]
            if error.code == .serverClosedConnection || error.code == .connectionError
                || sqlState?.hasPrefix("08") == true
            {
                if client === failedClient {
                    client = nil
                    runTask?.cancel()
                    runTask = nil
                }
                return AppError.connectionFailed("Connection lost: \(Self.formatPSQLError(error))")
            }
            if sqlState == "23503" {
                return AppError.foreignKeyViolation(Self.formatPSQLError(error))
            }
            return AppError.queryFailed(Self.formatPSQLError(error))
        default:
            return AppError.queryFailed(error.localizedDescription)
        }
    }

    /// Runs `body` in a transaction on one leased connection with `search_path`
    /// pinned to `pg_catalog`, so signatures rendered via `CatalogSignature`
    /// read the same on every connection — whatever `SET search_path` a Query
    /// tab session left on a pooled connection.
    private static func withCatalogSession<T>(
        client: PostgresClient,
        _ body: (PostgresConnection) async throws -> T
    ) async throws -> T {
        try await client.withConnection { connection in
            try await connection.query("BEGIN", logger: connection.logger)
            do {
                try await connection.query("SET LOCAL search_path = pg_catalog, pg_temp", logger: connection.logger)
                let result = try await body(connection)
                try await connection.query("COMMIT", logger: connection.logger)
                return result
            } catch {
                _ = try? await connection.query("ROLLBACK", logger: connection.logger)
                throw error
            }
        }
    }

    // MARK: - Drop

    func drop(_ object: DBObject, inDatabase database: String, timeout: TimeInterval) async throws -> String {
        guard let client else { throw AppError.notConnected }
        guard let keyword = Self.dropKeyword(for: object.type) else {
            throw AppError.validationFailed(["\(object.name) can't be dropped from the sidebar."])
        }
        let serverVersion = await detectServerVersion(client: client)
        let lookup = Self.dropTargetLookupQuery(for: object, serverVersion: serverVersion)
        do {
            // Everything runs on one connection in one transaction: the DROP
            // hits the database and catalog entry checked here, even if the
            // navigator points the client at another database meanwhile.
            return try await Self.withCatalogSession(client: client) { connection in
                if timeout > 0 {
                    try await connection.query(
                        PostgresQuery(unsafeSQL: "SET LOCAL statement_timeout = \(Int(timeout * 1000))"),
                        logger: connection.logger
                    )
                }
                let current = try await Self.firstString(
                    connection.query("SELECT current_database()", logger: connection.logger)
                )
                guard current == database else {
                    throw AppError.validationFailed([
                        "The sidebar was switching databases, so \(object.name) was not dropped. Try again.",
                    ])
                }
                let target: String
                if let lookup {
                    target = try await Self.resolveDropTarget(lookup, object: object, connection: connection)
                } else {
                    target = "\(quoteIdent(object.schema)).\(quoteIdent(object.name))"
                }
                let sql = "DROP \(keyword) \(target) CASCADE"
                try await connection.query(PostgresQuery(unsafeSQL: sql), logger: connection.logger)
                return sql
            }
        } catch {
            throw mapQueryError(error, from: client)
        }
    }

    /// Runs a drop-target lookup and requires exactly one match, so a stale or
    /// overloaded navigator entry never drops the wrong object. The target is
    /// rendered by the server with %I / format_type, never assembled here.
    private static func resolveDropTarget(
        _ lookup: PostgresQuery,
        object: DBObject,
        connection: PostgresConnection
    ) async throws -> String {
        var targets: [String] = []
        for try await row in try await connection.query(lookup, logger: connection.logger) {
            let (target,) = try row.decode(String.self)
            targets.append(target)
        }
        guard targets.count == 1, let target = targets.first else {
            throw AppError.validationFailed([targets.isEmpty
                    ? "\(object.name) no longer exists in schema \(object.schema). Choose Refresh (⌘R) and try again."
                    : "\(object.name) has several overloads. Drop the one you mean from the Query tab with its argument types."])
        }
        return target
    }

    static func dropKeyword(for type: DBObjectType) -> String? {
        switch type {
        case .table: return "TABLE"
        case .view: return "VIEW"
        case .materializedView: return "MATERIALIZED VIEW"
        case .sequence: return "SEQUENCE"
        case .type: return "TYPE"
        case .domain: return "DOMAIN"
        case .collation: return "COLLATION"
        case .foreignTable: return "FOREIGN TABLE"
        case .ftsConfiguration: return "TEXT SEARCH CONFIGURATION"
        case .ftsDictionary: return "TEXT SEARCH DICTIONARY"
        case .ftsParser: return "TEXT SEARCH PARSER"
        case .ftsTemplate: return "TEXT SEARCH TEMPLATE"
        case .function, .triggerFunction: return "FUNCTION"
        case .procedure: return "PROCEDURE"
        case .aggregate: return "AGGREGATE"
        case .operator: return "OPERATOR"
        default: return nil
        }
    }

    /// Catalog query returning the server-rendered DROP target for an
    /// overloadable object — one row per catalog entry of the same kind
    /// matching its navigator name — or `nil` for types addressed by plain
    /// `schema.name`. Must run inside `withCatalogSession`.
    static func dropTargetLookupQuery(for object: DBObject, serverVersion: Int) -> PostgresQuery? {
        let schema = object.schema
        let name = object.name
        if object.type == .operator {
            return """
                SELECT format('%I.%s (%s, %s)', n.nspname, o.oprname,
                    \(unescaped: CatalogSignature.operatorLeft), \(unescaped: CatalogSignature.operatorRight))
                FROM pg_operator o
                JOIN pg_namespace n ON o.oprnamespace = n.oid
                WHERE n.nspname = \(schema) AND \(unescaped: CatalogSignature.operator) = \(name)
                """
        }

        // Kind filters mirror the navigator listings. prokind is PG 11+.
        let hasProkind = serverVersion >= 11
        let returnsTrigger = "p.prorettype = 'pg_catalog.trigger'::pg_catalog.regtype"
        var args = CatalogSignature.routineArgs
        // Functions are listed with their signature; the other kinds by bare name.
        var match = "p.proname"
        let kindFilter: String
        switch object.type {
        case .function:
            match = CatalogSignature.routine
            kindFilter = (hasProkind ? "p.prokind = 'f'" : "NOT p.proisagg AND NOT p.proiswindow")
                + " AND NOT \(returnsTrigger)"
        case .triggerFunction:
            kindFilter = (hasProkind ? "p.prokind = 'f'" : "NOT p.proisagg") + " AND \(returnsTrigger)"
        case .procedure:
            guard hasProkind else { return nil }
            kindFilter = "p.prokind = 'p'"
        case .aggregate:
            kindFilter = hasProkind ? "p.prokind = 'a'" : "p.proisagg"
            // DROP AGGREGATE spells a zero-argument signature as (*).
            args = "CASE WHEN p.pronargs = 0 THEN '*' ELSE \(args) END"
        default:
            return nil
        }
        return """
            SELECT format('%I.%I(%s)', n.nspname, p.proname, \(unescaped: args))
            FROM pg_proc p
            JOIN pg_namespace n ON p.pronamespace = n.oid
            WHERE n.nspname = \(schema) AND \(unescaped: match) = \(name) AND \(unescaped: kindFilter)
            """
    }

    /// Runs `statements` in order on a single leased connection, optionally
    /// guarded by a server-side `statement_timeout` plus a client-side timer
    /// race. `timeout <= 0` means no limit: the statements run until they
    /// finish or the owning task is cancelled (Stop button), which cancels
    /// the running statement on the server.
    private static func runQueryOnConnection(
        _ statements: [String],
        maxRows: Int,
        timeout: TimeInterval,
        truncateCells: Bool,
        start: CFAbsoluteTime,
        connection: PostgresConnection,
        cancelBackend: @escaping @Sendable (Int32) -> Void
    ) async throws -> QueryResult {
        let hasTimeout = timeout > 0

        // One round trip: the backend PID Stop needs to cancel the statement,
        // and — when limited — a session `statement_timeout`, the server-side
        // guard in case the client-side cancellation doesn't get through.
        let setup: PostgresQuery = hasTimeout
            ? "SELECT pg_backend_pid(), set_config('statement_timeout', \(String(Int(timeout * 1000))), false)"
            : "SELECT pg_backend_pid(), ''"
        var backendPID: Int32?
        for try await row in try await connection.query(setup, logger: connection.logger) {
            backendPID = try PostgresRandomAccessRow(row)[0].decode(Int32.self)
        }

        // The connection returns to the pool when this scope ends, so the
        // timeout must be restored — success or failure — or later queries on
        // this connection would be silently capped. RESET (not `SET … = 0`)
        // restores the role/database default rather than assuming it was 0.
        // Retried once: a Stop racing the end of the query can cancel it.
        let resetTimeout = {
            // A query on a closed connection never completes; the pool drops
            // it anyway, so there's nothing to restore.
            guard hasTimeout, !connection.isClosed else { return }
            for attempt in 1 ... 2 {
                do {
                    let reset: EventLoopFuture<PostgresQueryResult> = connection.query(
                        PostgresQuery(unsafeSQL: "RESET statement_timeout"),
                        logger: connection.logger
                    )
                    _ = try await Self.result(of: reset, unlessClosed: connection)
                    return
                } catch is ConnectionClosed {
                    return
                } catch where attempt == 1 {
                    continue
                } catch {
                    Log.db.error("Failed to reset statement_timeout: \(String(describing: error), privacy: .public)")
                }
            }
        }

        let running = RunningStatement(pid: backendPID)
        do {
            let result = try await withThrowingTaskGroup(of: QueryResult.self) { group in
                group.addTask {
                    try await withTaskCancellationHandler {
                        defer { running.finish() }
                        var last: QueryResult?
                        for statement in statements {
                            try Task.checkCancellation()
                            last = try await Self.collectRows(
                                sql: statement, maxRows: maxRows, truncateCells: truncateCells,
                                start: start, connection: connection
                            )
                        }
                        try Task.checkCancellation()
                        guard let last else { throw AppError.queryFailed("There is no SQL statement to run.") }
                        return last
                    } onCancel: {
                        if let pid = running.pidIfRunning() { cancelBackend(pid) }
                    }
                }

                if hasTimeout {
                    group.addTask {
                        try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        throw AppError.queryTimeout
                    }
                }

                // Return whichever task finishes first, then cancel the other.
                // `withThrowingTaskGroup` also auto-cancels on throw, but doing
                // it explicitly prevents the timeout task from firing after
                // the query has already succeeded.
                defer { group.cancelAll() }
                guard let winner = try await group.next() else {
                    throw AppError.queryTimeout
                }
                return winner
            }
            await resetTimeout()
            return result
        } catch {
            await resetTimeout()
            throw error
        }
    }

    /// Thrown from the row callback to stop reading at `maxRows`.
    private struct RowLimitReached: Error {}

    /// The server closed the connection while a statement was running.
    struct ConnectionClosed: Error {}

    /// Awaits `future`, or fails with `ConnectionClosed` when the connection
    /// closes first: the driver doesn't always complete a query that was in
    /// flight (or sent) when the server dropped the connection.
    private static func result<T>(
        of future: EventLoopFuture<T>,
        unlessClosed connection: PostgresConnection
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let resume = ResumeOnce(continuation)
            future.whenComplete { resume($0) }
            connection.closeFuture.whenComplete { _ in resume(.failure(ConnectionClosed())) }
        }
    }

    /// Resumes a continuation from whichever event comes first.
    private final class ResumeOnce<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?

        init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }

        func callAsFunction(_ result: Result<T, Error>) {
            let pending: CheckedContinuation<T, Error>? = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            pending?.resume(with: result)
        }
    }

    /// Runs one statement and collects up to `maxRows` rows plus the
    /// affected-row count from its command tag.
    private static func collectRows(
        sql: String,
        maxRows: Int,
        truncateCells: Bool,
        start: CFAbsoluteTime,
        connection: PostgresConnection
    ) async throws -> QueryResult {
        let collector = RowCollector(maxRows: maxRows, truncateCells: truncateCells)

        // The callback form is the driver's only API that reports the command
        // tag ("UPDATE 5"); rows are decoded as they arrive.
        var metadata: PostgresQueryMetadata?
        do {
            let future = connection.query(PostgresQuery(unsafeSQL: sql), logger: connection.logger) { row in
                try collector.add(row)
            }
            metadata = try await Self.result(of: future, unlessClosed: connection)
        } catch where collector.reachedRowLimit {
            // Stopping at maxRows cancels the stream; the rows read are the result.
            metadata = nil
        }

        let (columns, rows, isTruncated) = collector.snapshot()
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        Log.perf.info("Query: \(elapsed, format: .fixed(precision: 3))s, \(rows.count) rows")

        return QueryResult(
            columns: columns,
            rows: rows,
            executionTime: elapsed,
            rowsAffected: metadata.flatMap(Self.affectedRows),
            isTruncated: isTruncated
        )
    }

    /// Rows changed by a data-modifying command, from its command tag; `nil`
    /// for commands that don't report one (SELECT, DDL, …).
    static func affectedRows(_ metadata: PostgresQueryMetadata) -> Int? {
        switch metadata.command {
        case "INSERT", "UPDATE", "DELETE", "COPY":
            return metadata.rows
        default:
            // The driver leaves tags it doesn't know (MERGE n) unparsed.
            let parts = metadata.command.split(separator: " ")
            guard parts.count == 2, parts[0] == "MERGE" else { return nil }
            return Int(parts[1])
        }
    }

    /// Accumulates decoded rows from the driver's row callback, which runs on
    /// the connection's event loop.
    private final class RowCollector: @unchecked Sendable {
        private let lock = NSLock()
        private let maxRows: Int
        private let truncateCells: Bool
        private var columns: [String] = []
        private var rows: [[CellValue]] = []
        private var isTruncated = false

        init(maxRows: Int, truncateCells: Bool) {
            self.maxRows = maxRows
            self.truncateCells = truncateCells
        }

        func add(_ row: PostgresRow) throws {
            let randomRow = PostgresRandomAccessRow(row)
            var cells: [CellValue] = []
            cells.reserveCapacity(randomRow.count)
            for i in 0 ..< randomRow.count {
                cells.append(DatabaseClient.decodeCellValue(randomRow[i], truncate: truncateCells))
            }
            let reachedLimit: Bool = lock.withLock {
                if columns.isEmpty {
                    columns = (0 ..< randomRow.count).map { randomRow[$0].columnName }
                }
                rows.append(cells)
                if rows.count >= maxRows { isTruncated = true }
                return isTruncated
            }
            if reachedLimit { throw RowLimitReached() }
        }

        var reachedRowLimit: Bool { lock.withLock { isTruncated } }

        func snapshot() -> (columns: [String], rows: [[CellValue]], isTruncated: Bool) {
            lock.withLock { (columns, rows, isTruncated) }
        }
    }

    /// The backend a Stop should cancel, cleared once the statements finish
    /// so a late Stop can't cancel the next user of the pooled connection.
    private final class RunningStatement: @unchecked Sendable {
        private let lock = NSLock()
        private var pid: Int32?

        init(pid: Int32?) { self.pid = pid }

        func pidIfRunning() -> Int32? { lock.withLock { pid } }
        func finish() { lock.withLock { pid = nil } }
    }

    /// Runs `EXPLAIN (FORMAT JSON, ANALYZE on/off, BUFFERS on/off) <sql>` and
    /// decodes the single JSON cell into a `QueryPlan`. ANALYZE actually
    /// executes the query — callers should confirm this with the user when the
    /// statement is DML.
    func explainQuery(
        _ sql: String,
        analyze: Bool,
        buffers: Bool,
        timeout: TimeInterval = 30.0
    ) async throws -> QueryPlan {
        let analyzeFlag = analyze ? "ON" : "OFF"
        let buffersFlag = buffers ? "ON" : "OFF"
        let wrapped = "EXPLAIN (FORMAT JSON, ANALYZE \(analyzeFlag), BUFFERS \(buffersFlag), VERBOSE OFF) \(sql)"

        // Plans for partitioned tables or wide joins easily exceed the
        // display cap applied by `runQuery`; a truncated document is not JSON.
        let result = try await execute([wrapped], maxRows: 1, timeout: timeout, truncateCells: false)
        guard let first = result.rows.first?.first, case let .text(jsonString) = first else {
            throw AppError.queryFailed("EXPLAIN returned no JSON output")
        }
        return try QueryPlan.decode(from: jsonString)
    }

    // MARK: - Cell Decoding

    /// Whole seconds only: the fraction is appended from the raw
    /// microseconds, which `Date` (a Double) can't carry exactly.
    private static let dateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Renders a timestamp (microseconds since 2000-01-01 UTC) as ISO 8601
    /// in UTC: milliseconds when the value has no finer digits, otherwise all
    /// six fractional digits (`2026-03-15T13:45:30.123456Z`).
    static func formatTimestamp(us: Int64) -> String {
        var seconds = us / 1_000_000
        var micros = us % 1_000_000
        if micros < 0 {
            seconds -= 1
            micros += 1_000_000
        }
        let date = Date(timeIntervalSinceReferenceDate: TimeInterval(seconds) - pgEpochOffsetFromAppleEpoch)
        let base = dateFormatter.string(from: date).dropLast() // drop "Z"
        let fraction = micros % 1000 == 0
            ? String(format: ".%03d", Int(micros / 1000))
            : String(format: ".%06d", Int(micros))
        return base + fraction + "Z"
    }

    private static let dateOnlyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Decode a PostgresCell to CellValue. Dispatches through `formatBinary`
    /// for binary-format cells, falls back to PostgresNIO's String decoder for
    /// text-format cells (and unknown binary types), and renders the wire bytes
    /// as `<binary>` only when both paths give up.
    ///
    /// When adding support for a new PostgreSQL type: add a case to
    /// `formatBinary(buffer:type:)` so the binary wire bytes get a proper
    /// textual rendering instead of leaking through as garbled UTF-8.
    fileprivate static func decodeCellValue(_ cell: PostgresCell, truncate shouldTruncate: Bool = true) -> CellValue {
        guard let bytes = cell.bytes else { return .null }

        if cell.format == .binary {
            var buf = bytes
            if let s = formatBinary(buffer: &buf, type: cell.dataType) {
                return .text(shouldTruncate ? truncate(s) : s)
            }
        }

        guard let v = try? cell.decode(String.self) else { return .text("<binary>") }
        return .text(shouldTruncate ? truncate(v) : v)
    }

    private static func truncate(_ s: String) -> String {
        // s.utf8.count is O(1) on native Swift strings, whereas s.count is O(N)
        // because Character grapheme-cluster counting walks the whole scalar
        // view. This runs once per cell for every page load — 6,000+ calls per
        // 200×30 page — so the O(N) form was a measurable hit on large blobs.
        // The 10 000-char cap is a soft display cap; using the byte count
        // instead of grapheme count means a string with multi-byte characters
        // gets truncated slightly sooner, which is acceptable for a preview.
        guard s.utf8.count > 10_000 else { return s }
        return String(s.prefix(10_000)) + "…"
    }

    /// Recursive binary decoder. Maps PG's wire format for one value of `type`
    /// to a textual representation that mirrors PG's standard text output as
    /// closely as possible. Recursive paths (range / multirange / array) call
    /// back into this function for the element / subtype.
    ///
    /// Returns nil on:
    /// - unknown OID (caller falls back to String decoding)
    /// - short/malformed buffer (caller surfaces "<binary>")
    private static func formatBinary(buffer: inout ByteBuffer, type: PostgresDataType) -> String? {
        switch type {
        // ── Scalars ────────────────────────────────────────────────────
        case .bool:
            return buffer.readInteger(as: UInt8.self).map { $0 == 0 ? "false" : "true" }
        case .int2:
            return buffer.readInteger(as: Int16.self).map(String.init)
        case .int4:
            return buffer.readInteger(as: Int32.self).map(String.init)
        case .int8:
            return buffer.readInteger(as: Int64.self).map(String.init)
        case .float4:
            return buffer.readInteger(as: UInt32.self).map { String(Double(Float(bitPattern: $0))) }
        case .float8:
            return buffer.readInteger(as: UInt64.self).map { String(Double(bitPattern: $0)) }
        case .oid, .regclass, .regproc, .regtype, .regrole, .regnamespace,
             .regprocedure, .regoper, .regoperator, .regconfig, .regdictionary,
             .regcollation, .xid, .cid:
            return buffer.readInteger(as: UInt32.self).map(String.init)
        case .xid8:
            return buffer.readInteger(as: UInt64.self).map(String.init)
        case .pgLSN:
            guard let v = buffer.readInteger(as: UInt64.self) else { return nil }
            return String(format: "%X/%X", UInt32(v >> 32), UInt32(v & 0xFFFFFFFF))

        case .numeric:
            return (try? Decimal(from: &buffer, type: .numeric, format: .binary, context: .default))?.description
        case .money:
            guard let raw = buffer.readInteger(as: Int64.self) else { return nil }
            let neg = raw < 0
            let abs = raw == .min ? UInt64(Int64.max) + 1 : UInt64(Swift.abs(raw))
            return String(format: "%@%llu.%02llu", neg ? "-" : "", abs / 100, abs % 100)
        case .uuid:
            return (try? UUID(from: &buffer, type: .uuid, format: .binary, context: .default))?.uuidString

        // ── Strings (treat as bytes-of-UTF-8) ──────────────────────────
        case .text, .varchar, .bpchar, .char, .name, .cstring, .json, .xml:
            return buffer.readString(length: buffer.readableBytes)
        case .jsonb:
            // jsonb prefixes a 1-byte version (currently always 1).
            guard let ver: UInt8 = buffer.readInteger(), ver == 1 else { return nil }
            return buffer.readString(length: buffer.readableBytes)

        // ── Date / time / interval ─────────────────────────────────────
        case .date:
            // 4-byte signed days from 2000-01-01 (PG epoch).
            guard let days = buffer.readInteger(as: Int32.self) else { return nil }
            if days == Int32.max { return "infinity" }
            if days == Int32.min { return "-infinity" }
            let sec = TimeInterval(days) * 86_400 - pgEpochOffsetFromAppleEpoch
            return dateOnlyFormatter.string(from: Date(timeIntervalSinceReferenceDate: sec))
        case .timestamp, .timestamptz:
            guard let us = buffer.readInteger(as: Int64.self) else { return nil }
            if us == Int64.max { return "infinity" }
            if us == Int64.min { return "-infinity" }
            return formatTimestamp(us: us)
        case .time:
            guard let us = buffer.readInteger(as: Int64.self) else { return nil }
            return formatTimeOfDay(us: us)
        case .timetz:
            guard let us = buffer.readInteger(as: Int64.self),
                  let zoneSec = buffer.readInteger(as: Int32.self) else { return nil }
            // PG sends the offset as seconds *west* of UTC; "+05:00" is -18000.
            return formatTimeOfDay(us: us) + formatTZOffset(secondsWestOfUTC: Int(zoneSec))
        case .interval:
            // Layout: 8-byte microseconds + 4-byte days + 4-byte months.
            guard let us = buffer.readInteger(as: Int64.self),
                  let days = buffer.readInteger(as: Int32.self),
                  let months = buffer.readInteger(as: Int32.self) else { return nil }
            return formatInterval(us: us, days: Int(days), months: Int(months))

        // ── Bit string ─────────────────────────────────────────────────
        case .bit, .varbit:
            // 4-byte length (in bits) + ceil(bits/8) bytes, MSB first.
            guard let bits = buffer.readInteger(as: Int32.self), bits >= 0 else { return nil }
            let byteCount = (Int(bits) + 7) / 8
            guard let bytes = buffer.readBytes(length: byteCount) else { return nil }
            var s = ""
            s.reserveCapacity(Int(bits))
            for i in 0 ..< Int(bits) {
                let bit = (bytes[i / 8] >> (7 - (i % 8))) & 1
                s.append(bit == 1 ? "1" : "0")
            }
            return s

        // ── Network ────────────────────────────────────────────────────
        case .inet, .cidr:
            return formatInet(buffer: &buffer, alwaysShowMask: type == .cidr)
        case .macaddr:
            return formatMacaddr(buffer: &buffer, byteCount: 6)
        case .macaddr8:
            return formatMacaddr(buffer: &buffer, byteCount: 8)

        // ── Geometric ──────────────────────────────────────────────────
        case .point:
            guard let x = readDouble(&buffer), let y = readDouble(&buffer) else { return nil }
            return "(\(x),\(y))"
        case .line:
            guard let a = readDouble(&buffer),
                  let b = readDouble(&buffer),
                  let c = readDouble(&buffer) else { return nil }
            return "{\(a),\(b),\(c)}"
        case .lseg:
            guard let x1 = readDouble(&buffer), let y1 = readDouble(&buffer),
                  let x2 = readDouble(&buffer), let y2 = readDouble(&buffer) else { return nil }
            return "[(\(x1),\(y1)),(\(x2),\(y2))]"
        case .box:
            guard let x1 = readDouble(&buffer), let y1 = readDouble(&buffer),
                  let x2 = readDouble(&buffer), let y2 = readDouble(&buffer) else { return nil }
            return "(\(x1),\(y1)),(\(x2),\(y2))"
        case .circle:
            guard let x = readDouble(&buffer), let y = readDouble(&buffer),
                  let r = readDouble(&buffer) else { return nil }
            return "<(\(x),\(y)),\(r)>"
        case .path:
            guard let closed: UInt8 = buffer.readInteger(),
                  let n = buffer.readInteger(as: Int32.self), n >= 0 else { return nil }
            var pts: [String] = []
            pts.reserveCapacity(Int(n))
            for _ in 0 ..< Int(n) {
                guard let x = readDouble(&buffer), let y = readDouble(&buffer) else { return nil }
                pts.append("(\(x),\(y))")
            }
            let body = pts.joined(separator: ",")
            // closed=1 → parenthesized, closed=0 → bracketed (open path).
            return closed == 0 ? "[\(body)]" : "(\(body))"
        case .polygon:
            guard let n = buffer.readInteger(as: Int32.self), n >= 0 else { return nil }
            var pts: [String] = []
            pts.reserveCapacity(Int(n))
            for _ in 0 ..< Int(n) {
                guard let x = readDouble(&buffer), let y = readDouble(&buffer) else { return nil }
                pts.append("(\(x),\(y))")
            }
            return "(\(pts.joined(separator: ",")))"

        // ── Bytea — skip rendering raw bytes ───────────────────────────
        case .bytea:
            return "<binary>"

        // ── Range types ────────────────────────────────────────────────
        case .int4Range:    return formatRange(buffer: &buffer, subtype: .int4)
        case .int8Range:    return formatRange(buffer: &buffer, subtype: .int8)
        case .numrange:     return formatRange(buffer: &buffer, subtype: .numeric)
        case .tsrange:      return formatRange(buffer: &buffer, subtype: .timestamp)
        case .tstzrange:    return formatRange(buffer: &buffer, subtype: .timestamptz)
        case .daterange:    return formatRange(buffer: &buffer, subtype: .date)

        // ── Multirange types ───────────────────────────────────────────
        case .int4multirange:   return formatMultirange(buffer: &buffer, subtype: .int4)
        case .int8multirange:   return formatMultirange(buffer: &buffer, subtype: .int8)
        case .nummultirange:    return formatMultirange(buffer: &buffer, subtype: .numeric)
        case .tsmultirange:     return formatMultirange(buffer: &buffer, subtype: .timestamp)
        case .tstzmultirange:   return formatMultirange(buffer: &buffer, subtype: .timestamptz)
        case .datemultirange:   return formatMultirange(buffer: &buffer, subtype: .date)

        // ── Arrays ─────────────────────────────────────────────────────
        // Element type comes from the array binary header itself, so we don't
        // need a per-array-OID switch — anything matching the array OID list
        // (or, conservatively, anything whose binary header parses) is fed
        // through `formatArray`.
        default:
            if isArrayOID(type) {
                return formatArray(buffer: &buffer)
            }
            // Unknown OIDs are most often user-defined composite types
            // (CREATE TYPE x AS (...)). Try parsing as a composite — the
            // binary layout is self-describing so a header that doesn't
            // look like a composite naturally fails the validation guards
            // and we fall through to the bytea label.
            if let s = formatComposite(buffer: &buffer) {
                return s
            }
            return nil
        }
    }

    /// Seconds between Foundation's reference date (2001-01-01 UTC) and PG's
    /// epoch (2000-01-01 UTC). 366 days; 2000 was a leap year.
    private static let pgEpochOffsetFromAppleEpoch: TimeInterval = 31_622_400

    private static func readDouble(_ buf: inout ByteBuffer) -> Double? {
        buf.readInteger(as: UInt64.self).map { Double(bitPattern: $0) }
    }

    /// Formats `us` (microseconds since midnight) as "HH:MM:SS" or
    /// "HH:MM:SS.uuuuuu" when fractional seconds are present.
    private static func formatTimeOfDay(us: Int64) -> String {
        let totalSec = us / 1_000_000
        let frac = us % 1_000_000
        let hh = totalSec / 3600
        let mm = (totalSec % 3600) / 60
        let ss = totalSec % 60
        if frac == 0 {
            return String(format: "%02lld:%02lld:%02lld", hh, mm, ss)
        }
        // Trim trailing zeros from the fractional part (matches PG's display).
        var fracStr = String(format: "%06lld", frac)
        while fracStr.last == "0" { fracStr.removeLast() }
        return String(format: "%02lld:%02lld:%02lld.%@", hh, mm, ss, fracStr)
    }

    /// Converts PG's "seconds west of UTC" timezone offset to a "+HH:MM" /
    /// "-HH:MM" suffix.
    private static func formatTZOffset(secondsWestOfUTC: Int) -> String {
        // east of UTC = -secondsWest
        let east = -secondsWestOfUTC
        let sign = east >= 0 ? "+" : "-"
        let abs = Swift.abs(east)
        let hh = abs / 3600
        let mm = (abs % 3600) / 60
        return String(format: "%@%02d:%02d", sign, hh, mm)
    }

    /// Renders a PG interval (months / days / microseconds) in PG's standard
    /// text form, e.g. "1 year 2 mons 3 days 04:05:06.789".
    private static func formatInterval(us: Int64, days: Int, months: Int) -> String {
        var parts: [String] = []
        if months != 0 {
            let years = months / 12
            let mons = months % 12
            if years != 0 { parts.append("\(years) year\(Swift.abs(years) == 1 ? "" : "s")") }
            if mons != 0 { parts.append("\(mons) mon\(Swift.abs(mons) == 1 ? "" : "s")") }
        }
        if days != 0 { parts.append("\(days) day\(Swift.abs(days) == 1 ? "" : "s")") }
        if us != 0 {
            let neg = us < 0
            let absUs = neg ? -us : us
            let totalSec = absUs / 1_000_000
            let frac = absUs % 1_000_000
            let hh = totalSec / 3600
            let mm = (totalSec % 3600) / 60
            let ss = totalSec % 60
            let signed = (neg ? "-" : "") + String(format: "%02lld:%02lld:%02lld", hh, mm, ss)
            if frac == 0 {
                parts.append(signed)
            } else {
                var fracStr = String(format: "%06lld", frac)
                while fracStr.last == "0" { fracStr.removeLast() }
                parts.append("\(signed).\(fracStr)")
            }
        }
        return parts.isEmpty ? "00:00:00" : parts.joined(separator: " ")
    }

    /// Decodes a PG range value. Layout: 1-byte flags + (per non-infinite
    /// bound) 4-byte length + subtype payload. Empty ranges short-circuit
    /// before any bound bytes are read.
    private static func formatRange(buffer: inout ByteBuffer, subtype: PostgresDataType) -> String? {
        guard let flags: UInt8 = buffer.readInteger() else { return nil }
        if flags & 0x01 != 0 { return "empty" } // RANGE_EMPTY

        let lowerInc = flags & 0x02 != 0
        let upperInc = flags & 0x04 != 0
        let lowerInf = flags & 0x08 != 0
        let upperInf = flags & 0x10 != 0

        func readBound() -> String? {
            guard let len = buffer.readInteger(as: Int32.self), len >= 0 else { return nil }
            guard var sub = buffer.readSlice(length: Int(len)) else { return nil }
            return formatBinary(buffer: &sub, type: subtype)
        }

        let lo = lowerInf ? "" : (readBound() ?? "?")
        let hi = upperInf ? "" : (readBound() ?? "?")
        return "\(lowerInc ? "[" : "(")\(lo),\(hi)\(upperInc ? "]" : ")")"
    }

    /// Decodes a PG composite (record / row) binary payload. Layout:
    /// 4-byte field count, then per field: 4-byte type OID + 4-byte length
    /// (or -1 for NULL) + N bytes of subtype binary. Renders as PG's text
    /// form, e.g. `(field1,field2,...)`. NULL fields show as empty between
    /// commas to match PG's psql output.
    ///
    /// Field count is bounded to a sane upper limit so a buffer that *isn't*
    /// a composite (e.g. random bytea) doesn't sail through validation.
    /// Returns nil if the header looks wrong; caller falls back to `<binary>`.
    private static func formatComposite(buffer: inout ByteBuffer) -> String? {
        let start = buffer.readerIndex
        guard let fieldCount = buffer.readInteger(as: Int32.self),
              fieldCount >= 0, fieldCount <= 512
        else {
            buffer.moveReaderIndex(to: start)
            return nil
        }
        if fieldCount == 0 { return "()" }

        var fields: [String] = []
        fields.reserveCapacity(Int(fieldCount))
        for _ in 0 ..< Int(fieldCount) {
            guard let fieldOID = buffer.readInteger(as: UInt32.self),
                  let len = buffer.readInteger(as: Int32.self)
            else {
                buffer.moveReaderIndex(to: start)
                return nil
            }
            if len < 0 {
                fields.append("")
                continue
            }
            guard var sub = buffer.readSlice(length: Int(len)) else {
                buffer.moveReaderIndex(to: start)
                return nil
            }
            let raw = formatBinary(buffer: &sub, type: PostgresDataType(fieldOID)) ?? ""
            fields.append(quoteCompositeField(raw))
        }
        return "(\(fields.joined(separator: ",")))"
    }

    /// Quotes a composite field the way PG does in its text output: bare
    /// content for simple values, double-quoted with backslash escapes when
    /// the value contains a comma, parenthesis, quote, backslash, or
    /// whitespace.
    private static func quoteCompositeField(_ s: String) -> String {
        if s.isEmpty { return "" }
        let needsQuote = s.contains(where: { c in
            c == "," || c == "(" || c == ")" || c == "\"" || c == "\\" || c.isWhitespace
        })
        if !needsQuote { return s }
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// Decodes a PG multirange — count followed by length-prefixed range
    /// payloads. Renders as "{[a,b),[c,d)}".
    private static func formatMultirange(buffer: inout ByteBuffer, subtype: PostgresDataType) -> String? {
        guard let count = buffer.readInteger(as: Int32.self), count >= 0 else { return nil }
        var ranges: [String] = []
        ranges.reserveCapacity(Int(count))
        for _ in 0 ..< Int(count) {
            guard let len = buffer.readInteger(as: Int32.self), len >= 0,
                  var sub = buffer.readSlice(length: Int(len)),
                  let r = formatRange(buffer: &sub, subtype: subtype)
            else { return nil }
            ranges.append(r)
        }
        return "{\(ranges.joined(separator: ","))}"
    }

    /// Decodes a PG array. Header: ndim, hasnull, element OID, then per-dim
    /// (dim length, lower bound), then (length, payload) per element. NULL
    /// elements are signalled by length = -1.
    private static func formatArray(buffer: inout ByteBuffer) -> String? {
        guard let ndim = buffer.readInteger(as: Int32.self),
              let _ = buffer.readInteger(as: Int32.self), // hasnull flag — informational, we just check len == -1 per element
              let elemOID = buffer.readInteger(as: UInt32.self),
              ndim >= 0, ndim <= 6
        else { return nil }

        if ndim == 0 { return "{}" }

        var dims: [Int] = []
        dims.reserveCapacity(Int(ndim))
        for _ in 0 ..< Int(ndim) {
            guard let dimLen = buffer.readInteger(as: Int32.self),
                  let _ = buffer.readInteger(as: Int32.self), // lower bound — discarded; PG default is 1
                  dimLen >= 0
            else { return nil }
            dims.append(Int(dimLen))
        }

        let total = dims.reduce(1, *)
        let elemType = PostgresDataType(elemOID)
        var elements: [String] = []
        elements.reserveCapacity(total)
        for _ in 0 ..< total {
            guard let len = buffer.readInteger(as: Int32.self) else { return nil }
            if len < 0 {
                elements.append("NULL")
                continue
            }
            guard var sub = buffer.readSlice(length: Int(len)) else { return nil }
            elements.append(formatBinary(buffer: &sub, type: elemType) ?? "?")
        }

        return formatNestedArray(elements: elements[...], dims: dims, depth: 0)
    }

    /// Recursively reshapes a flat list of formatted elements into PG's nested
    /// `{{a,b},{c,d}}` array text form.
    private static func formatNestedArray(elements: ArraySlice<String>, dims: [Int], depth: Int) -> String {
        if depth == dims.count - 1 {
            return "{" + elements.map(quoteArrayElement).joined(separator: ",") + "}"
        }
        let chunkSize = dims.dropFirst(depth + 1).reduce(1, *)
        var pieces: [String] = []
        pieces.reserveCapacity(dims[depth])
        var idx = elements.startIndex
        for _ in 0 ..< dims[depth] {
            let next = elements.index(idx, offsetBy: chunkSize)
            pieces.append(formatNestedArray(elements: elements[idx ..< next], dims: dims, depth: depth + 1))
            idx = next
        }
        return "{" + pieces.joined(separator: ",") + "}"
    }

    /// Quotes an array element the way PG does: bare for plain content, double
    /// quoted with backslash escapes for content containing punctuation.
    private static func quoteArrayElement(_ s: String) -> String {
        if s == "NULL" { return "NULL" }
        let needsQuote = s.isEmpty || s.contains(where: { c in
            c == "," || c == "{" || c == "}" || c == "\"" || c == "\\" || c.isWhitespace
        })
        if !needsQuote { return s }
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// Decodes an `inet`/`cidr` payload from the supplied buffer (shared with
    /// the recursive range/array decoders).
    private static func formatInet(buffer: inout ByteBuffer, alwaysShowMask: Bool) -> String? {
        guard let family: UInt8 = buffer.readInteger(),
              let bits: UInt8 = buffer.readInteger(),
              let _: UInt8 = buffer.readInteger(),
              let nb: UInt8 = buffer.readInteger(),
              let bytes = buffer.readBytes(length: Int(nb))
        else { return nil }

        let address: String
        let maxBits: UInt8
        switch family {
        case 2:
            guard bytes.count == 4 else { return nil }
            address = bytes.map(String.init).joined(separator: ".")
            maxBits = 32
        case 3:
            guard bytes.count == 16 else { return nil }
            address = formatIPv6(bytes: bytes)
            maxBits = 128
        default:
            return nil
        }
        return (alwaysShowMask || bits != maxBits) ? "\(address)/\(bits)" : address
    }

    /// Formats 16 raw IPv6 bytes as a colon-separated string, collapsing the
    /// longest run of zero groups (length ≥ 2) to "::" per RFC 5952.
    static func formatIPv6(bytes: [UInt8]) -> String {
        var groups: [UInt16] = []
        groups.reserveCapacity(8)
        for i in stride(from: 0, to: 16, by: 2) {
            groups.append((UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1]))
        }

        var bestStart = -1, bestLen = 0
        var curStart = -1, curLen = 0
        for (i, g) in groups.enumerated() {
            if g == 0 {
                if curStart == -1 { curStart = i }
                curLen += 1
                if curLen > bestLen { bestStart = curStart; bestLen = curLen }
            } else {
                curStart = -1; curLen = 0
            }
        }

        let hex: (UInt16) -> String = { String($0, radix: 16) }
        guard bestLen >= 2 else {
            return groups.map(hex).joined(separator: ":")
        }
        let head = groups[0 ..< bestStart].map(hex).joined(separator: ":")
        let tail = groups[(bestStart + bestLen) ..< groups.count].map(hex).joined(separator: ":")
        return "\(head)::\(tail)"
    }

    /// Formats a `macaddr`/`macaddr8` body (already past any preamble).
    private static func formatMacaddr(buffer: inout ByteBuffer, byteCount: Int) -> String? {
        guard let bytes = buffer.readBytes(length: byteCount), bytes.count == byteCount else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    /// Whether the given OID is a built-in array type. Composite/user-defined
    /// arrays (e.g. _user_role for an enum array) carry dynamic OIDs; for
    /// those we fall back to PostgresNIO's String decoder (PG happens to send
    /// arrays as text-format-friendly bytes for many common cases) rather
    /// than mis-parse a composite as an array.
    private static func isArrayOID(_ type: PostgresDataType) -> Bool {
        switch type {
        case .boolArray, .byteaArray, .charArray, .nameArray, .int2Array, .int2vectorArray,
             .int4Array, .regprocArray, .textArray, .tidArray, .xidArray, .cidArray,
             .oidvectorArray, .bpcharArray, .varcharArray, .int8Array, .pointArray,
             .lsegArray, .pathArray, .boxArray, .float4Array, .float8Array, .polygonArray,
             .oidArray, .aclitemArray, .macaddrArray, .inetArray, .timestampArray,
             .dateArray, .timeArray, .timestamptzArray, .intervalArray, .numericArray,
             .cstringArray, .timetzArray, .bitArray, .varbitArray, .refcursorArray,
             .regprocedureArray, .regoperArray, .regoperatorArray, .regclassArray,
             .regtypeArray, .recordArray, .pgLSNArray, .tsvectorArray, .gtsvectorArray,
             .tsqueryArray, .regconfigArray, .regdictionaryArray, .jsonbArray,
             .numrangeArray, .tsrangeArray, .tstzrangeArray, .daterangeArray,
             .jsonpathArray, .regnamespaceArray, .regroleArray, .regcollationArray,
             .int4multirangeArray, .nummultirangeArray, .tsmultirangeArray,
             .tstzmultirangeArray, .datemultirangeArray, .int8multirangeArray,
             .xid8Array, .xmlArray, .jsonArray, .lineArray, .cidrArray, .circleArray,
             .macaddr8Array, .moneyArray, .int4RangeArray, .int8RangeArray:
            return true
        default:
            return false
        }
    }

    // MARK: - Error Formatting

    /// Extracts the human-readable message and detail from a PSQLError,
    /// falling back to the localized description.
    private static func formatPSQLError(_ error: PSQLError) -> String {
        guard let serverInfo = error.serverInfo else {
            return describeClientSideError(error)
        }

        var parts: [String] = []
        if let message = serverInfo[.message] {
            parts.append(message)
        }
        if let detail = serverInfo[.detail] {
            parts.append(detail)
        }

        return parts.isEmpty ? error.localizedDescription : parts.joined(separator: "\n")
    }

    /// Readable text for driver errors that carry no server message (network,
    /// TLS, auth negotiation). PSQLError's own description is deliberately
    /// generic, which left users with "PSQLError error 1".
    private static func describeClientSideError(_ error: PSQLError) -> String {
        var text: String
        switch error.code {
        case .connectionError where String(describing: error.underlying as Any).contains("failedToValidateHostname"):
            text = "SSL handshake failed: the server certificate is not valid for this host name. "
                + "Check the host, or use SSL mode Verify CA to check only the certificate chain."
        case .connectionError where error.underlying is NIOSSLError:
            text = String(describing: error.underlying!).contains("CERTIFICATE_VERIFY_FAILED")
                ? "SSL handshake failed: the server certificate could not be verified. "
                + "Choose the server's CA certificate, or turn on \u{201C}Don't verify server certificate\u{201D} "
                + "with SSL mode Prefer or Require."
                : "SSL handshake failed."
        case .connectionError:
            text = "Could not reach the server."
        case .sslUnsupported:
            text = "The server does not accept SSL connections, but the selected SSL mode requires SSL."
        case .failedToAddSSLHandler:
            text = "Could not start an SSL session."
        case .authMechanismRequiresPassword:
            text = "The server requires a password."
        case .unsupportedAuthMechanism:
            text = "The server requested an authentication method that is not supported."
        case .saslError:
            text = "SCRAM authentication failed."
        case .serverClosedConnection:
            text = "The server closed the connection."
        case .clientClosedConnection:
            text = "The connection was closed."
        default:
            text = error.code.description
        }
        if let underlying = error.underlying {
            text += " (\(String(describing: underlying)))"
        }
        return text
    }

    // MARK: - Introspection

    func listSchemas() async throws -> [String] {
        if let cached = cachedSchemas { return cached }
        guard let client else { throw AppError.notConnected }

        let sql = """
            SELECT schema_name
            FROM information_schema.schemata
            WHERE schema_name NOT IN ('pg_catalog', 'information_schema')
              AND schema_name NOT LIKE 'pg_%'
            ORDER BY schema_name
            """
        var schemas: [String] = []
        let rows = try await client.query(PostgresQuery(unsafeSQL: sql))
        for try await row in rows {
            let (name,) = try row.decode(String.self)
            schemas.append(name)
        }
        cachedSchemas = schemas
        Log.db.info("Loaded \(schemas.count) schemas")
        return schemas
    }

    /// Runs a single-column name-selecting query and wraps each row in a
    /// DBObject of the given type. Used for the 7 dedicated `list*` methods
    /// plus the inline lists inside `listAllSchemaObjects`.
    ///
    /// Accepts a `PostgresQuery` so callers bind user-supplied schema/table
    /// names as parameters instead of hand-escaping into the SQL.
    /// Pass `catalogSession: true` when the query renders a `CatalogSignature`.
    private func fetchNamedObjects(
        client: PostgresClient,
        schema: String,
        query: PostgresQuery,
        type: DBObjectType,
        catalogSession: Bool = false
    ) async throws -> [DBObject] {
        if catalogSession {
            return try await Self.withCatalogSession(client: client) { connection in
                try await Self.decodeNamedObjects(
                    connection.query(query, logger: connection.logger), schema: schema, type: type
                )
            }
        }
        return try await Self.decodeNamedObjects(client.query(query), schema: schema, type: type)
    }

    private static func decodeNamedObjects(
        _ rows: PostgresRowSequence,
        schema: String,
        type: DBObjectType
    ) async throws -> [DBObject] {
        var result: [DBObject] = []
        for try await row in rows {
            let (name,) = try row.decode(String.self)
            result.append(DBObject(schema: schema, name: name, type: type))
        }
        return result
    }

    /// Memoized list fetcher. Hits the per-schema cache before issuing a query
    /// and stores the result back under the given key. Logging stays centralized
    /// so each call site doesn't repeat the `Log.db.info` line.
    /// Uses getter/setter closures because KeyPath can't address actor-isolated
    /// properties.
    private func cachedList(
        read: () -> [DBObject]?,
        write: ([DBObject]) -> Void,
        schema: String,
        label: String,
        type: DBObjectType,
        query: PostgresQuery
    ) async throws -> [DBObject] {
        if let cached = read() { return cached }
        guard let client else { throw AppError.notConnected }
        let list = try await fetchNamedObjects(client: client, schema: schema, query: query, type: type)
        write(list)
        Log.db.info("Loaded \(list.count) \(label) in schema \(schema, privacy: .public)")
        return list
    }

    func listTables(schema: String) async throws -> [DBObject] {
        return try await cachedList(
            read: { self.cachedTables.get(schema) },
            write: { self.cachedTables.set(schema, $0) },
            schema: schema, label: "tables", type: .table,
            query: """
                SELECT table_name
                FROM information_schema.tables
                WHERE table_schema = \(schema) AND table_type = 'BASE TABLE'
                ORDER BY table_name
                """
        )
    }

    func listViews(schema: String) async throws -> [DBObject] {
        return try await cachedList(
            read: { self.cachedViews.get(schema) },
            write: { self.cachedViews.set(schema, $0) },
            schema: schema, label: "views", type: .view,
            query: """
                SELECT table_name
                FROM information_schema.views
                WHERE table_schema = \(schema)
                ORDER BY table_name
                """
        )
    }

    func listMaterializedViews(schema: String) async throws -> [DBObject] {
        return try await cachedList(
            read: { self.cachedMatViews.get(schema) },
            write: { self.cachedMatViews.set(schema, $0) },
            schema: schema, label: "materialized views", type: .materializedView,
            query: """
                SELECT matviewname
                FROM pg_matviews
                WHERE schemaname = \(schema)
                ORDER BY matviewname
                """
        )
    }

    func listFunctions(schema: String) async throws -> [DBObject] {
        if let cached = cachedFunctions.get(schema) { return cached }
        guard let client else { throw AppError.notConnected }

        let pgVersion = await detectServerVersion(client: client)
        // PostgresQuery interpolation binds `\(schema)` as a parameter; the
        // version-dependent `kindFilter` is a static SQL fragment so it goes
        // into the SQL verbatim via unsafe interpolation.
        let kindFilter = pgVersion >= 11 ? "p.prokind = 'f'" : "NOT p.proisagg AND NOT p.proiswindow"
        // oidvectortypes(proargtypes) returns the IN-arg data types only —
        // the exact form regprocedure expects when looking the function up
        // for getObjectDDL. PG18's pg_get_function_identity_arguments now
        // includes parameter names too, which would break that round-trip.
        let query: PostgresQuery = """
            SELECT \(unescaped: CatalogSignature.routine) AS func_sig
            FROM pg_proc p
            JOIN pg_namespace n ON p.pronamespace = n.oid
            WHERE n.nspname = \(schema)
              AND \(unescaped: kindFilter)
              AND NOT EXISTS (SELECT 1 FROM pg_type t WHERE t.oid = p.prorettype AND t.typname = 'trigger')
            ORDER BY p.proname
            """
        let functions = try await fetchNamedObjects(
            client: client, schema: schema, query: query, type: .function, catalogSession: true
        )
        cachedFunctions.set(schema, functions)
        Log.db.info("Loaded \(functions.count) functions in schema \(schema, privacy: .public)")
        return functions
    }

    func listSequences(schema: String) async throws -> [DBObject] {
        return try await cachedList(
            read: { self.cachedSequences.get(schema) },
            write: { self.cachedSequences.set(schema, $0) },
            schema: schema, label: "sequences", type: .sequence,
            query: """
                SELECT sequence_name
                FROM information_schema.sequences
                WHERE sequence_schema = \(schema)
                ORDER BY sequence_name
                """
        )
    }

    func listTypes(schema: String) async throws -> [DBObject] {
        return try await cachedList(
            read: { self.cachedTypes.get(schema) },
            write: { self.cachedTypes.set(schema, $0) },
            schema: schema, label: "types", type: .type,
            query: """
                SELECT t.typname
                FROM pg_type t
                JOIN pg_namespace n ON t.typnamespace = n.oid
                WHERE n.nspname = \(schema)
                  AND t.typtype IN ('e', 'c', 'd', 'r')
                  AND NOT EXISTS (SELECT 1 FROM pg_class c WHERE c.reltype = t.oid AND c.relkind IN ('r','v','m','S'))
                ORDER BY t.typname
                """
        )
    }

    func listAllSchemaObjects(schema: String) async throws -> SchemaObjects {
        guard let client else { throw AppError.notConnected }

        // Detect server version for version-dependent queries
        let pgVersion = await detectServerVersion(client: client)

        // Run all queries in parallel. `listX(schema:)` methods use the
        // per-type cache; the inline queries below pull object types not
        // exposed by dedicated `list*` APIs, so they hit pg_catalog directly.
        async let tables = listTables(schema: schema)
        async let views = listViews(schema: schema)
        async let matViews = listMaterializedViews(schema: schema)
        async let functions = listFunctions(schema: schema)
        async let sequences = listSequences(schema: schema)
        async let types = listTypes(schema: schema)

        // Version-dependent fragments are server-derived, never user input —
        // safe to splice via `unescaped:` interpolation.
        let aggFilter = pgVersion >= 11 ? "p.prokind = 'a'" : "p.proisagg = true"
        async let aggregates = fetchNamedObjects(client: client, schema: schema, query: """
            SELECT p.proname FROM pg_proc p
            JOIN pg_namespace n ON p.pronamespace = n.oid
            WHERE n.nspname = \(schema) AND \(unescaped: aggFilter)
            ORDER BY p.proname
            """, type: .aggregate)

        async let collations = fetchNamedObjects(client: client, schema: schema, query: """
            SELECT c.collname FROM pg_collation c
            JOIN pg_namespace n ON c.collnamespace = n.oid
            WHERE n.nspname = \(schema)
            ORDER BY c.collname
            """, type: .collation)

        async let domains = fetchNamedObjects(client: client, schema: schema, query: """
            SELECT domain_name FROM information_schema.domains
            WHERE domain_schema = \(schema)
            ORDER BY domain_name
            """, type: .domain)

        async let ftsConfigs = fetchNamedObjects(client: client, schema: schema, query: """
            SELECT cfgname FROM pg_ts_config c
            JOIN pg_namespace n ON c.cfgnamespace = n.oid
            WHERE n.nspname = \(schema)
            ORDER BY cfgname
            """, type: .ftsConfiguration)

        async let ftsDicts = fetchNamedObjects(client: client, schema: schema, query: """
            SELECT dictname FROM pg_ts_dict d
            JOIN pg_namespace n ON d.dictnamespace = n.oid
            WHERE n.nspname = \(schema)
            ORDER BY dictname
            """, type: .ftsDictionary)

        async let ftsParsers = fetchNamedObjects(client: client, schema: schema, query: """
            SELECT prsname FROM pg_ts_parser p
            JOIN pg_namespace n ON p.prsnamespace = n.oid
            WHERE n.nspname = \(schema)
            ORDER BY prsname
            """, type: .ftsParser)

        async let ftsTemplates = fetchNamedObjects(client: client, schema: schema, query: """
            SELECT tmplname FROM pg_ts_template t
            JOIN pg_namespace n ON t.tmplnamespace = n.oid
            WHERE n.nspname = \(schema)
            ORDER BY tmplname
            """, type: .ftsTemplate)

        async let foreignTables = fetchNamedObjects(client: client, schema: schema, query: """
            SELECT c.relname FROM pg_class c
            JOIN pg_namespace n ON c.relnamespace = n.oid
            WHERE n.nspname = \(schema) AND c.relkind = 'f'
            ORDER BY c.relname
            """, type: .foreignTable)

        async let operators = fetchNamedObjects(client: client, schema: schema, query: """
            SELECT \(unescaped: CatalogSignature.operator) FROM pg_operator o
            JOIN pg_namespace n ON o.oprnamespace = n.oid
            WHERE n.nspname = \(schema)
            ORDER BY 1
            """, type: .operator, catalogSession: true)

        // PG 11 introduced prokind; earlier versions have neither procedures
        // nor a reliable way to filter them out. Skip the fetch entirely there.
        async let procedures: [DBObject] = pgVersion >= 11
            ? fetchNamedObjects(client: client, schema: schema, query: """
                SELECT p.proname FROM pg_proc p
                JOIN pg_namespace n ON p.pronamespace = n.oid
                WHERE n.nspname = \(schema) AND p.prokind = 'p'
                ORDER BY p.proname
                """, type: .procedure)
            : []

        let triggerKindFilter = pgVersion >= 11 ? "AND p.prokind = 'f'" : "AND NOT p.proisagg"
        async let triggerFunctions = fetchNamedObjects(client: client, schema: schema, query: """
            SELECT p.proname FROM pg_proc p
            JOIN pg_namespace n ON p.pronamespace = n.oid
            JOIN pg_type t ON p.prorettype = t.oid
            WHERE n.nspname = \(schema) AND t.typname = 'trigger' \(unescaped: triggerKindFilter)
            ORDER BY p.proname
            """, type: .triggerFunction)

        return SchemaObjects(
            aggregates: try await aggregates,
            collations: try await collations,
            domains: try await domains,
            ftsConfigurations: try await ftsConfigs,
            ftsDictionaries: try await ftsDicts,
            ftsParsers: try await ftsParsers,
            ftsTemplates: try await ftsTemplates,
            foreignTables: try await foreignTables,
            functions: try await functions,
            materializedViews: try await matViews,
            operators: try await operators,
            procedures: try await procedures,
            sequences: try await sequences,
            tables: try await tables,
            triggerFunctions: try await triggerFunctions,
            types: try await types,
            views: try await views
        )
    }

    private func detectServerVersion(client: PostgresClient) async -> Int {
        if let cached = cachedServerVersion { return cached }
        do {
            let rows = try await client.query("SHOW server_version_num")
            for try await row in rows {
                if let (vStr,) = try? row.decode(String.self), let num = Int(vStr) {
                    let version = num / 10000
                    cachedServerVersion = version
                    return version
                }
            }
        } catch {}
        return 14
    }

    func getColumns(schema: String, table: String) async throws -> [ColumnInfo] {
        let cacheKey = "\(schema).\(table)"
        if let cached = cachedColumns.get(cacheKey) { return cached }
        guard let client else { throw AppError.notConnected }

        let pkNames = try await getPrimaryKeys(schema: schema, table: table)
        let pkSet = Set(pkNames)

        // information_schema.columns carries all the SQL-standard fields
        // (and filters out dropped/system columns); joining pg_attribute adds
        // the catalog's real type rendering. format_type keeps the typmod and
        // names extension/domain/composite types instead of "USER-DEFINED".
        // Note: format_type omits a schema prefix only when the type is on the
        // session's search_path, so off-path types come back qualified
        // (e.g. "qa.geography" or "qa.mood") — valid in ALTER/DML as well.
        let query: PostgresQuery = """
            SELECT ic.column_name, ic.ordinal_position, ic.data_type, ic.is_nullable, ic.column_default,
                   ic.character_maximum_length, ic.udt_name, ic.numeric_precision, ic.numeric_scale,
                   ic.is_identity, ic.identity_generation,
                   pg_catalog.format_type(a.atttypid, a.atttypmod) AS formatted_type,
                   a.atttypid::bigint AS type_oid
            FROM information_schema.columns ic
            JOIN pg_catalog.pg_namespace n ON n.nspname = ic.table_schema
            JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = ic.table_name
            JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid
                                          AND a.attname = ic.column_name
                                          AND a.attnum > 0
                                          AND NOT a.attisdropped
            WHERE ic.table_schema = \(schema)
              AND ic.table_name = \(table)
            ORDER BY ic.ordinal_position
            """
        var columns: [ColumnInfo] = []
        let rows = try await client.query(query)
        for try await row in rows {
            let randomRow = PostgresRandomAccessRow(row)
            let name = try randomRow["column_name"].decode(String.self)
            let ordinal = Int(try randomRow["ordinal_position"].decode(Int32.self))
            let dataType = try randomRow["data_type"].decode(String.self)
            let nullable = try randomRow["is_nullable"].decode(String.self)
            let defaultVal = try? randomRow["column_default"].decode(String?.self)
            let maxLength = try? randomRow["character_maximum_length"].decode(Int?.self)
            let udtName = try? randomRow["udt_name"].decode(String?.self)
            let numericPrecision = try? randomRow["numeric_precision"].decode(Int?.self)
            let numericScale = try? randomRow["numeric_scale"].decode(Int?.self)
            let isIdentityStr = try? randomRow["is_identity"].decode(String?.self)
            let identityGeneration = try? randomRow["identity_generation"].decode(String?.self)
            let formattedType = try? randomRow["formatted_type"].decode(String?.self)
            let typeOID = try? randomRow["type_oid"].decode(Int64?.self)

            columns.append(ColumnInfo(
                name: name,
                ordinalPosition: ordinal,
                dataType: dataType,
                isNullable: nullable == "YES",
                columnDefault: defaultVal ?? nil,
                characterMaximumLength: maxLength ?? nil,
                isPrimaryKey: pkSet.contains(name),
                udtName: udtName ?? nil,
                numericPrecision: numericPrecision ?? nil,
                numericScale: numericScale ?? nil,
                isIdentity: (isIdentityStr ?? nil) == "YES",
                identityGeneration: identityGeneration ?? nil,
                formattedType: formattedType ?? nil,
                typeOID: (typeOID ?? nil).map(Int.init)
            ))
        }
        cachedColumns.set(cacheKey, columns)
        Log.db.info("Loaded \(columns.count) columns for \(cacheKey, privacy: .public)")
        return columns
    }

    func getPrimaryKeys(schema: String, table: String) async throws -> [String] {
        let cacheKey = "\(schema).\(table)"
        if let cached = cachedPrimaryKeys.get(cacheKey) { return cached }
        guard let client else { throw AppError.notConnected }

        let query: PostgresQuery = """
            SELECT a.attname
            FROM pg_index i
            JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey)
            JOIN pg_class c ON c.oid = i.indrelid
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE i.indisprimary
              AND n.nspname = \(schema)
              AND c.relname = \(table)
            ORDER BY a.attnum
            """
        var keys: [String] = []
        let rows = try await client.query(query)
        for try await row in rows {
            let (name,) = try row.decode(String.self)
            keys.append(name)
        }
        cachedPrimaryKeys.set(cacheKey, keys)
        Log.db.info("Loaded \(keys.count) primary keys for \(cacheKey, privacy: .public)")
        return keys
    }

    func getApproximateRowCount(schema: String, table: String) async throws -> Int64 {
        guard let client else { throw AppError.notConnected }

        let query: PostgresQuery = """
            SELECT reltuples::bigint AS approx_count
            FROM pg_class c
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = \(schema)
              AND c.relname = \(table)
            """
        let rows = try await client.query(query)
        for try await row in rows {
            let (count,) = try row.decode(Int64.self)
            if count >= 0 {
                return count
            }
            // reltuples = -1 means ANALYZE has never run; fall back to exact count
            let countSQL = "SELECT COUNT(*) FROM \(quoteIdent(schema)).\(quoteIdent(table))"
            let countRows = try await client.query(PostgresQuery(unsafeSQL: countSQL))
            for try await countRow in countRows {
                let (exact,) = try countRow.decode(Int64.self)
                return exact
            }
        }
        return 0
    }

    func listDatabases() async throws -> [String] {
        guard let client else { throw AppError.notConnected }

        let sql = """
            SELECT datname
            FROM pg_database
            WHERE datistemplate = false
            ORDER BY datname
            """
        var databases: [String] = []
        let rows = try await client.query(PostgresQuery(unsafeSQL: sql))
        for try await row in rows {
            let (name,) = try row.decode(String.self)
            databases.append(name)
        }
        Log.db.info("Loaded \(databases.count) databases")
        return databases
    }

    func switchDatabase(to database: String, profile: ConnectionProfile, password: String?, sshPassword: String? = nil) async throws {
        // Tear down only the PostgreSQL client — leave the SSH tunnel running.
        runTask?.cancel()
        runTask = nil
        client = nil
        await invalidateCache()
        Log.db.info("PostgreSQL client disconnected for database switch (tunnel preserved)")

        var newProfile = profile
        newProfile.database = database

        // Reuse the existing tunnel if we still have one; otherwise start a
        // fresh tunnel (or dial directly for non-tunneled profiles).
        let host: String
        let port: Int
        if newProfile.useSSHTunnel, await sshTunnel.isActive {
            host = "127.0.0.1"
            port = Int(await sshTunnel.tunnelLocalPort)
        } else {
            (host, port) = try await resolveConnectionEndpoint(profile: newProfile, sshPassword: sshPassword)
        }

        try await establishClient(
            host: host, port: port,
            username: newProfile.username, password: password,
            database: newProfile.database, ssl: newProfile.sslSettings,
            tlsServerName: Self.tlsServerName(for: newProfile),
            displayEndpoint: "\(newProfile.host):\(newProfile.port)",
            cleanupOnFailure: { [weak self] in
                // Preserve SSH tunnel on switch failure so the caller can retry.
                await self?.teardownPostgresClient()
            }
        )

        Log.db.info("Switched to database \(database, privacy: .public) on \(host, privacy: .public):\(port)")
    }

    /// Tears down the PostgresNIO client and cache without touching the SSH
    /// tunnel — used during database switches so the tunnel can be reused.
    private func teardownPostgresClient() async {
        runTask?.cancel()
        runTask = nil
        client = nil
        await invalidateCache()
    }

    /// Splits a signature like "my_func(integer, text)" into ("my_func", "integer, text").
    /// Returns (name, "") when no parentheses are present.
    private func splitFunctionSignature(_ name: String) -> (base: String, args: String) {
        guard let parenIdx = name.firstIndex(of: "("), name.hasSuffix(")") else {
            return (name, "")
        }
        let base = String(name[name.startIndex ..< parenIdx])
        let argsStart = name.index(after: parenIdx)
        let argsEnd = name.index(before: name.endIndex)
        let args = argsStart < argsEnd ? String(name[argsStart ..< argsEnd]) : ""
        return (base, args)
    }

    func getObjectDDL(schema: String, name: String, type: DBObjectType) async throws -> String {
        guard let client else { throw AppError.notConnected }

        let query = makeObjectDDLQuery(schema: schema, name: name, type: type)
        do {
            // Operators are matched by their rendered signature and functions by
            // a regprocedure cast; both resolve type names via search_path, so
            // they only identify the listed object inside a catalog session.
            let ddl = [.operator, .function, .procedure, .triggerFunction].contains(type)
                ? try await Self.withCatalogSession(client: client) { connection in
                    try await Self.firstString(connection.query(query, logger: connection.logger))
                }
                : try await Self.firstString(client.query(query))
            return ddl ?? "-- Definition not available"
        } catch let error as PSQLError {
            // Surface the server's actual error in the Definition pane instead
            // of letting it bubble up as the generic NSError text
            // "(PostgresNIO.PSQLError error 1.)". Server-side PG errors are
            // useful (e.g. "is an aggregate function") and should be readable.
            return "-- Error loading definition for \(schema).\(name):\n-- \(Self.formatPSQLError(error))"
        }
    }

    private static func firstString(_ rows: PostgresRowSequence) async throws -> String? {
        for try await row in rows {
            if let (value,) = try? row.decode(String.self) {
                return value
            }
        }
        return nil
    }

    /// Resolves one pg_proc entry into a typed `FunctionMetadata`. The Run sheet
    /// uses this to render typed inputs and to build a SELECT/CALL with explicit
    /// per-arg type casts — without those casts, ambiguous overloads fail at
    /// resolution time (e.g. `'42'` could match `f(int)` or `f(text)`).
    /// Shared SELECT for `getFunctionMetadata` — both lookup paths (by
    /// regprocedure signature, by schema+name) need the identical column list.
    private static let functionMetadataSelect = """
        SELECT
            n.nspname,
            p.proname,
            '(' || COALESCE(oidvectortypes(p.proargtypes), '') || ')' AS arg_sig,
            p.prokind::text AS prokind,
            p.proretset,
            pg_catalog.format_type(p.prorettype, NULL) AS rettype,
            (SELECT typname FROM pg_type WHERE oid = p.prorettype) AS rettype_internal,
            -- Anonymous positional args show as NULL in proargnames,
            -- which breaks PostgresNIO array decoding. Coalesce each
            -- NULL to '' so the array elements are uniformly text;
            -- empty strings are treated as "no name" downstream.
            CASE
                WHEN p.proargnames IS NULL THEN NULL
                ELSE ARRAY(SELECT COALESCE(n, '')
                           FROM unnest(p.proargnames) WITH ORDINALITY AS u(n, ord)
                           ORDER BY ord)
            END AS proargnames,
            -- Same NULL/index hygiene as proargnames: when modes are
            -- declared, every element is set, so we can decode plain text[].
            CASE
                WHEN p.proargmodes IS NULL THEN NULL
                ELSE ARRAY(SELECT m::text
                           FROM unnest(p.proargmodes) WITH ORDINALITY AS u(m, ord)
                           ORDER BY ord)
            END AS proargmodes,
            -- proargtypes is an `oidvector` with 0-based indexing; casting
            -- to oid[] preserves that, and PostgresNIO's array decoder
            -- rejects non-1-based arrays. Re-aggregate via unnest so the
            -- result is a regular 1-based int[].
            (SELECT array_agg(a::int ORDER BY ord)
             FROM unnest(COALESCE(p.proallargtypes, p.proargtypes::oid[]))
                  WITH ORDINALITY AS u(a, ord)) AS argtypes,
            p.pronargdefaults,
            p.pronargs
        FROM pg_proc p
        JOIN pg_namespace n ON p.pronamespace = n.oid
        """

    func getFunctionMetadata(schema: String, name: String) async throws -> FunctionMetadata {
        guard let client else { throw AppError.notConnected }

        // The signature is embedded in `name` for overloaded functions
        // ("foo(integer, text)"). Round-trip it through regprocedure to
        // pin down a single pg_proc OID even when the function is overloaded.
        let (baseName, argList) = splitFunctionSignature(name)
        let hasSignature = !argList.isEmpty && argList != "*"

        let query: PostgresQuery
        if hasSignature {
            // The cast input is parsed like SQL source, so both identifier
            // parts must be quoted or a CamelCase / spaced / dotted name
            // resolves to the wrong thing (or nothing). The whole literal is
            // still a bind parameter — quoting here is for correctness, not
            // injection safety.
            let regprocLiteral = "\(quoteIdent(schema)).\(quoteIdent(baseName))(\(argList))"
            query = """
                \(unescaped: Self.functionMetadataSelect)
                WHERE p.oid = \(regprocLiteral)::regprocedure
                LIMIT 1
                """
        } else {
            query = """
                \(unescaped: Self.functionMetadataSelect)
                WHERE n.nspname = \(schema) AND p.proname = \(baseName)
                LIMIT 1
                """
        }

        // The regprocedure cast resolves type names via search_path; pin it so
        // it finds the overload the navigator listed.
        let rows = try await Self.withCatalogSession(client: client) { connection in
            var collected: [PostgresRow] = []
            for try await row in try await connection.query(query, logger: connection.logger) {
                collected.append(row)
            }
            return collected
        }
        for row in rows {
            // PostgresNIO's auto-tuple decode caps out before 12 fields;
            // use column-keyed access. `proargnames` can contain NULL
            // elements when some params are anonymous, so decode as
            // `[String?]`. `proargmodes` and `argtypes` are all-or-nothing
            // (NULL as a whole, or no NULLs inside), so the plain element
            // types are safe.
            let ra = PostgresRandomAccessRow(row)
            let nspname = try ra["nspname"].decode(String.self)
            let proname = try ra["proname"].decode(String.self)
            let argSig = try ra["arg_sig"].decode(String.self)
            let prokind = try? ra["prokind"].decode(String.self)
            let proretset = try ra["proretset"].decode(Bool.self)
            let rettype = try ra["rettype"].decode(String.self)
            let rettypeInternal = try? ra["rettype_internal"].decode(String.self)
            // Empty strings stand in for NULL — the SQL above coalesces them
            // so PostgresNIO can decode the array cleanly.
            let proargnames = (try? ra["proargnames"].decode([String].self))
            let proargmodes = (try? ra["proargmodes"].decode([String].self))
            let argtypes = (try? ra["argtypes"].decode([Int].self)) ?? []
            let pronargdefaults = try ra["pronargdefaults"].decode(Int16.self)

            let kind = decodeFunctionKind(prokind)
            let parameters = try await buildParameterList(
                client: client,
                argtypes: argtypes,
                proargnames: proargnames,
                proargmodes: proargmodes,
                defaultsCount: Int(pronargdefaults)
            )
            let isTable = parameters.contains(where: { $0.mode == FunctionParameterMode.tableColumn })
            let returnInfo = FunctionReturn(
                typeName: rettype,
                isSetReturning: proretset,
                isVoid: rettypeInternal == "void",
                isTrigger: rettypeInternal == "trigger" || rettypeInternal == "event_trigger",
                isTable: isTable
            )
            return FunctionMetadata(
                schema: nspname,
                name: proname,
                signature: argSig,
                kind: kind,
                parameters: parameters,
                returnInfo: returnInfo
            )
        }
        throw AppError.queryFailed("Function \(schema).\(name) not found")
    }

    /// Translates pg_proc.prokind ('f'/'p'/'a'/'w') into our enum. On PG < 11
    /// prokind is absent — the caller will pass NULL, and we default to
    /// .function because the version-specific function lister already filters
    /// out aggregates/windows on older versions.
    private func decodeFunctionKind(_ prokind: String?) -> FunctionKind {
        switch prokind {
        case "p": return .procedure
        case "a": return .aggregate
        case "w": return .window
        default: return .function
        }
    }

    /// Resolves argtype OIDs to formatted type names in one round-trip and
    /// folds in names / modes / default flags from `pg_proc`. The default flag
    /// is calculated positionally: PG stores defaults aligned to the *trailing*
    /// `pronargdefaults` input parameters.
    private func buildParameterList(
        client: PostgresClient,
        argtypes: [Int],
        proargnames: [String]?,
        proargmodes: [String]?,
        defaultsCount: Int
    ) async throws -> [FunctionParameter] {
        guard !argtypes.isEmpty else { return [] }

        var typeNames: [Int: String] = [:]
        // Resolve all OIDs in one go to avoid N round-trips for a wide signature.
        // Cast oid → int4 so PostgresNIO decodes it as Swift Int without OID-type ambiguity.
        let oidLiterals = argtypes.map(String.init).joined(separator: ",")
        let typeQuery: PostgresQuery = """
            SELECT t.oid::int, pg_catalog.format_type(t.oid, NULL)
            FROM pg_type t
            WHERE t.oid = ANY(\(unescaped: "ARRAY[\(oidLiterals)]::oid[]"))
            """
        let typeRows = try await client.query(typeQuery)
        for try await row in typeRows {
            let (oid, name) = try row.decode((Int, String).self)
            typeNames[oid] = name
        }

        // Count input-mode params so we know which positions carry a DEFAULT.
        let modes: [FunctionParameterMode] = argtypes.indices.map { idx in
            guard let proargmodes, idx < proargmodes.count else { return .in }
            return FunctionParameterMode(rawValue: proargmodes[idx]) ?? .in
        }
        let inputModePositions = modes.enumerated()
            .filter { $0.element.takesInput }
            .map { $0.offset }
        let defaultedPositions = Set(inputModePositions.suffix(defaultsCount))

        var params: [FunctionParameter] = []
        for (idx, oid) in argtypes.enumerated() {
            let position = idx + 1
            let name: String? = {
                guard let proargnames, idx < proargnames.count else { return nil }
                let raw = proargnames[idx]
                return raw.isEmpty ? nil : raw
            }()
            let mode = modes[idx]
            let typeName = typeNames[oid] ?? "unknown"
            params.append(FunctionParameter(
                position: position,
                name: name,
                mode: mode,
                typeName: typeName,
                hasDefault: defaultedPositions.contains(idx)
            ))
        }
        return params
    }

    /// Builds the parameterized lookup query for each DDL object type.
    /// Schema/name are always bound as parameters — both in WHERE filters
    /// and in the `CREATE …` string reconstructions, where text parameters
    /// concatenate into the output just like string literals did.
    private func makeObjectDDLQuery(schema: String, name: String, type: DBObjectType) -> PostgresQuery {
        switch type {
        case .function, .procedure, .triggerFunction:
            // `name` may include args like "my_func(integer, text)". Match by
            // full identity signature via regprocedure so overloads resolve to
            // the exact function the user is viewing. Fall back to name-only
            // lookup only when the signature can't be formed.
            let (baseName, argList) = splitFunctionSignature(name)
            let hasArgs = !argList.isEmpty && argList != "*"
            if hasArgs {
                // Quote both identifier parts — the regprocedure cast parses
                // its input like SQL source, so CamelCase / spaced names need
                // quoting to resolve. The literal itself is a bind parameter.
                let regprocLiteral = "\(quoteIdent(schema)).\(quoteIdent(baseName))(\(argList))"
                return """
                    SELECT pg_get_functiondef(p.oid)
                    FROM pg_proc p
                    WHERE p.oid = \(regprocLiteral)::regprocedure
                    LIMIT 1
                    """
            }
            return """
                SELECT pg_get_functiondef(p.oid)
                FROM pg_proc p
                JOIN pg_namespace n ON p.pronamespace = n.oid
                WHERE n.nspname = \(schema) AND p.proname = \(baseName)
                LIMIT 1
                """
        case .aggregate:
            // pg_get_functiondef errors on aggregate OIDs ("is an aggregate
            // function"), so reconstruct CREATE AGGREGATE from pg_aggregate
            // ourselves: state transition function (SFUNC), state type (STYPE),
            // optional final function and initial value.
            let (baseName, _) = splitFunctionSignature(name)
            return """
                SELECT 'CREATE AGGREGATE ' || n.nspname || '.' || p.proname
                    || '(' || COALESCE(pg_get_function_identity_arguments(p.oid), '') || ') ('
                    || chr(10) || '  SFUNC = ' || a.aggtransfn::regproc::text
                    || ',' || chr(10) || '  STYPE = ' || pg_catalog.format_type(a.aggtranstype, NULL)
                    || CASE WHEN a.aggfinalfn <> 0
                            THEN ',' || chr(10) || '  FINALFUNC = ' || a.aggfinalfn::regproc::text
                            ELSE '' END
                    || CASE WHEN a.agginitval IS NOT NULL
                            THEN ',' || chr(10) || '  INITCOND = ' || quote_literal(a.agginitval)
                            ELSE '' END
                    || chr(10) || ');'
                FROM pg_aggregate a
                JOIN pg_proc p ON p.oid = a.aggfnoid
                JOIN pg_namespace n ON n.oid = p.pronamespace
                WHERE n.nspname = \(schema) AND p.proname = \(baseName)
                LIMIT 1
                """
        case .view:
            return """
                SELECT 'CREATE OR REPLACE VIEW ' || \(schema) || '.' || \(name) || ' AS ' || chr(10) || pg_get_viewdef(c.oid, true)
                FROM pg_class c
                JOIN pg_namespace n ON c.relnamespace = n.oid
                WHERE n.nspname = \(schema) AND c.relname = \(name) AND c.relkind = 'v'
                """
        case .materializedView:
            return """
                SELECT 'CREATE MATERIALIZED VIEW ' || \(schema) || '.' || \(name) || ' AS ' || chr(10) || pg_get_viewdef(c.oid, true)
                FROM pg_class c
                JOIN pg_namespace n ON c.relnamespace = n.oid
                WHERE n.nspname = \(schema) AND c.relname = \(name) AND c.relkind = 'm'
                """
        case .sequence:
            return """
                SELECT 'CREATE SEQUENCE ' || \(schema) || '.' || \(name) || chr(10)
                    || '  INCREMENT ' || increment_by || chr(10)
                    || '  MINVALUE ' || min_value || chr(10)
                    || '  MAXVALUE ' || max_value || chr(10)
                    || '  START ' || start_value || chr(10)
                    || '  CACHE ' || cache_size
                    || CASE WHEN cycle THEN chr(10) || '  CYCLE' ELSE '' END || ';'
                FROM pg_sequences
                WHERE schemaname = \(schema) AND sequencename = \(name)
                """
        case .type:
            return """
                SELECT CASE t.typtype
                    WHEN 'e' THEN 'CREATE TYPE ' || \(schema) || '.' || \(name) || ' AS ENUM (' || chr(10)
                        || string_agg('  ' || quote_literal(e.enumlabel), ',' || chr(10) ORDER BY e.enumsortorder)
                        || chr(10) || ');'
                    WHEN 'c' THEN 'CREATE TYPE ' || \(schema) || '.' || \(name) || ' AS (' || chr(10)
                        || (SELECT string_agg('  ' || a.attname || ' ' || pg_catalog.format_type(a.atttypid, a.atttypmod), ',' || chr(10) ORDER BY a.attnum)
                            FROM pg_attribute a WHERE a.attrelid = t.typrelid AND a.attnum > 0 AND NOT a.attisdropped)
                        || chr(10) || ');'
                    WHEN 'd' THEN pg_catalog.format_type(t.oid, NULL)
                    ELSE '-- Type definition not available'
                END AS ddl
                FROM pg_type t
                JOIN pg_namespace n ON t.typnamespace = n.oid
                LEFT JOIN pg_enum e ON t.typtype = 'e' AND e.enumtypid = t.oid
                WHERE n.nspname = \(schema) AND t.typname = \(name)
                GROUP BY t.typtype, t.typrelid, t.oid
                """
        case .domain:
            return """
                SELECT 'CREATE DOMAIN ' || \(schema) || '.' || \(name) || ' AS '
                    || pg_catalog.format_type(t.typbasetype, t.typtypmod)
                    || COALESCE(' DEFAULT ' || t.typdefault, '')
                    || COALESCE(chr(10) || string_agg('  CONSTRAINT ' || con.conname || ' ' || pg_get_constraintdef(con.oid), chr(10)), '')
                    || ';'
                FROM pg_type t
                JOIN pg_namespace n ON t.typnamespace = n.oid
                LEFT JOIN pg_constraint con ON con.contypid = t.oid
                WHERE n.nspname = \(schema) AND t.typname = \(name)
                GROUP BY t.typbasetype, t.typtypmod, t.typdefault
                """
        case .collation:
            return """
                SELECT 'CREATE COLLATION ' || \(schema) || '.' || \(name) || ' ('
                    || 'LOCALE = ' || quote_literal(COALESCE(c.collcollate, ''))
                    || ');'
                FROM pg_collation c
                JOIN pg_namespace n ON c.collnamespace = n.oid
                WHERE n.nspname = \(schema) AND c.collname = \(name)
                """
        case .foreignTable:
            return """
                SELECT 'CREATE FOREIGN TABLE ' || \(schema) || '.' || \(name) || ' (' || chr(10)
                    || string_agg('  ' || a.attname || ' ' || pg_catalog.format_type(a.atttypid, a.atttypmod), ',' || chr(10) ORDER BY a.attnum)
                    || chr(10) || ') SERVER ' || s.srvname || ';'
                FROM pg_class c
                JOIN pg_namespace n ON c.relnamespace = n.oid
                JOIN pg_foreign_table ft ON ft.ftrelid = c.oid
                JOIN pg_foreign_server s ON ft.ftserver = s.oid
                JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
                WHERE n.nspname = \(schema) AND c.relname = \(name)
                GROUP BY s.srvname
                """
        case .ftsConfiguration:
            return "SELECT '-- FTS Configuration: ' || \(name) || chr(10) || '-- Use pg_ts_config_map for details'"
        case .ftsDictionary:
            return "SELECT '-- FTS Dictionary: ' || \(name) || chr(10) || '-- Use pg_ts_dict for details'"
        case .ftsParser:
            return "SELECT '-- FTS Parser: ' || \(name) || chr(10) || '-- Use pg_ts_parser for details'"
        case .ftsTemplate:
            return "SELECT '-- FTS Template: ' || \(name) || chr(10) || '-- Use pg_ts_template for details'"
        case .operator:
            return """
                SELECT '-- Operator: ' || o.oprname || chr(10)
                    || '-- Left type: ' || COALESCE(lt.typname, 'NONE') || chr(10)
                    || '-- Right type: ' || COALESCE(rt.typname, 'NONE') || chr(10)
                    || '-- Result type: ' || res.typname || chr(10)
                    || '-- Function: ' || p.proname
                FROM pg_operator o
                JOIN pg_namespace n ON o.oprnamespace = n.oid
                LEFT JOIN pg_type lt ON o.oprleft = lt.oid
                LEFT JOIN pg_type rt ON o.oprright = rt.oid
                JOIN pg_type res ON o.oprresult = res.oid
                JOIN pg_proc p ON o.oprcode = p.oid
                WHERE n.nspname = \(schema) AND \(unescaped: CatalogSignature.operator) = \(name)
                LIMIT 1
                """
        case .table:
            // Reconstruct CREATE TABLE from pg_catalog. PostgreSQL has no built-in
            // pg_get_tabledef(), so we compose:
            //   - column definitions (type, default, NOT NULL, generated/identity)
            //   - table-level constraints (PK, UNIQUE, FK, CHECK, EXCLUDE)
            //   - PARTITION BY clause for partitioned parents (relkind 'p')
            //   - secondary CREATE INDEX statements (skip the ones backing constraints)
            //   - table and column comments
            return """
                WITH t AS (
                    SELECT c.oid AS reloid, n.nspname AS schema, c.relname AS name, c.relkind
                    FROM pg_class c
                    JOIN pg_namespace n ON c.relnamespace = n.oid
                    WHERE n.nspname = \(schema) AND c.relname = \(name) AND c.relkind IN ('r', 'p')
                ),
                cols AS (
                    SELECT
                        a.attnum,
                        quote_ident(a.attname) AS col_name,
                        pg_catalog.format_type(a.atttypid, a.atttypmod) AS col_type,
                        CASE WHEN a.attnotnull THEN ' NOT NULL' ELSE '' END AS null_clause,
                        CASE
                            WHEN a.attidentity = 'a' THEN ' GENERATED ALWAYS AS IDENTITY'
                            WHEN a.attidentity = 'd' THEN ' GENERATED BY DEFAULT AS IDENTITY'
                            WHEN a.attgenerated = 's' THEN ' GENERATED ALWAYS AS (' || pg_get_expr(d.adbin, d.adrelid) || ') STORED'
                            WHEN d.adbin IS NOT NULL THEN ' DEFAULT ' || pg_get_expr(d.adbin, d.adrelid)
                            ELSE ''
                        END AS def_clause
                    FROM pg_attribute a
                    JOIN t ON a.attrelid = t.reloid
                    LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
                    WHERE a.attnum > 0 AND NOT a.attisdropped
                ),
                column_lines AS (
                    SELECT string_agg('    ' || col_name || ' ' || col_type || def_clause || null_clause,
                                      E',\n' ORDER BY attnum) AS list
                    FROM cols
                ),
                cons AS (
                    SELECT
                        con.conname,
                        pg_get_constraintdef(con.oid) AS def,
                        CASE con.contype
                            WHEN 'p' THEN 1 WHEN 'u' THEN 2 WHEN 'f' THEN 3
                            WHEN 'c' THEN 4 WHEN 'x' THEN 5 ELSE 6
                        END AS sort_order
                    FROM pg_constraint con
                    JOIN t ON con.conrelid = t.reloid
                    -- PG17+ stores NOT NULL as named constraints (contype 'n').
                    -- They're already covered by the per-column "NOT NULL" we
                    -- emit, so skip them to avoid duplicate CONSTRAINT lines.
                    WHERE con.contype <> 'n'
                ),
                constraint_lines AS (
                    SELECT string_agg('    CONSTRAINT ' || quote_ident(conname) || ' ' || def,
                                      E',\n' ORDER BY sort_order, conname) AS list
                    FROM cons
                ),
                partition_clause AS (
                    SELECT ' PARTITION BY ' || pg_get_partkeydef(t.reloid) AS clause
                    FROM t
                    WHERE t.relkind = 'p' AND pg_get_partkeydef(t.reloid) IS NOT NULL
                ),
                indexes_def AS (
                    SELECT string_agg(pg_get_indexdef(i.indexrelid) || ';',
                                      E'\n' ORDER BY ic.relname) AS list
                    FROM pg_index i
                    JOIN pg_class ic ON ic.oid = i.indexrelid
                    JOIN t ON i.indrelid = t.reloid
                    WHERE NOT EXISTS (
                        SELECT 1 FROM pg_constraint cn WHERE cn.conindid = i.indexrelid
                    )
                ),
                table_comment AS (
                    SELECT 'COMMENT ON TABLE ' || quote_ident(t.schema) || '.' || quote_ident(t.name)
                        || ' IS ' || quote_literal(obj_description(t.reloid, 'pg_class')) || ';' AS line
                    FROM t
                    WHERE obj_description(t.reloid, 'pg_class') IS NOT NULL
                ),
                column_comments AS (
                    SELECT string_agg(
                        'COMMENT ON COLUMN ' || quote_ident(t.schema) || '.' || quote_ident(t.name)
                        || '.' || quote_ident(a.attname) || ' IS '
                        || quote_literal(col_description(a.attrelid, a.attnum)) || ';',
                        E'\n' ORDER BY a.attnum
                    ) AS list
                    FROM pg_attribute a
                    JOIN t ON a.attrelid = t.reloid
                    WHERE a.attnum > 0 AND NOT a.attisdropped
                      AND col_description(a.attrelid, a.attnum) IS NOT NULL
                )
                SELECT 'CREATE TABLE ' || quote_ident(t.schema) || '.' || quote_ident(t.name) || E' (\n'
                    || (SELECT list FROM column_lines)
                    || COALESCE(E',\n' || (SELECT list FROM constraint_lines WHERE list IS NOT NULL), '')
                    || E'\n)'
                    || COALESCE((SELECT clause FROM partition_clause), '')
                    || ';'
                    || COALESCE(E'\n\n' || (SELECT list FROM indexes_def WHERE list IS NOT NULL), '')
                    || COALESCE(E'\n\n' || (SELECT line FROM table_comment), '')
                    || COALESCE(E'\n\n' || (SELECT list FROM column_comments WHERE list IS NOT NULL), '')
                FROM t
                """
        }
    }

    // MARK: - Per-table Metadata (Indexes / Constraints / Triggers / Partitions)

    func listIndexes(schema: String, table: String) async throws -> [IndexInfo] {
        guard let client else { throw AppError.notConnected }
        // `regexp_replace` strips everything after USING … to keep the column
        // list separate from index method in `pg_get_indexdef`; instead we
        // rely on pg_catalog columns directly for structured fields.
        let query: PostgresQuery = """
            SELECT i.relname AS name,
                   am.amname AS method,
                   idx.indisunique AS is_unique,
                   idx.indisprimary AS is_primary,
                   idx.indpred IS NOT NULL AS is_partial,
                   pg_get_indexdef(idx.indexrelid) AS defn,
                   ARRAY(
                       SELECT pg_get_indexdef(idx.indexrelid, k + 1, true)
                       FROM generate_subscripts(idx.indkey, 1) AS k
                   ) AS cols
            FROM pg_index idx
            JOIN pg_class i ON i.oid = idx.indexrelid
            JOIN pg_class t ON t.oid = idx.indrelid
            JOIN pg_namespace n ON n.oid = t.relnamespace
            JOIN pg_am am ON am.oid = i.relam
            WHERE n.nspname = \(schema) AND t.relname = \(table)
            ORDER BY i.relname
            """
        var result: [IndexInfo] = []
        let rows = try await client.query(query)
        for try await row in rows {
            let ra = PostgresRandomAccessRow(row)
            let name = try ra["name"].decode(String.self)
            let method = try ra["method"].decode(String.self)
            let isUnique = try ra["is_unique"].decode(Bool.self)
            let isPrimary = try ra["is_primary"].decode(Bool.self)
            let isPartial = try ra["is_partial"].decode(Bool.self)
            let cols = (try? ra["cols"].decode([String].self)) ?? []
            result.append(IndexInfo(
                schema: schema, table: table, name: name, columns: cols,
                isUnique: isUnique, isPrimary: isPrimary, method: method, isPartial: isPartial
            ))
        }
        return result
    }

    func listConstraints(schema: String, table: String) async throws -> [ConstraintInfo] {
        guard let client else { throw AppError.notConnected }
        let query: PostgresQuery = """
            SELECT c.conname AS name,
                   c.contype AS kind,
                   pg_get_constraintdef(c.oid) AS defn,
                   (SELECT ARRAY_AGG(a.attname ORDER BY k.ord)
                      FROM unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord)
                      JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.attnum
                   ) AS cols,
                   rn.nspname AS ref_schema,
                   rc.relname AS ref_table,
                   (SELECT ARRAY_AGG(a.attname ORDER BY k.ord)
                      FROM unnest(COALESCE(c.confkey, '{}'::smallint[])) WITH ORDINALITY AS k(attnum, ord)
                      JOIN pg_attribute a ON a.attrelid = c.confrelid AND a.attnum = k.attnum
                   ) AS ref_cols
            FROM pg_constraint c
            JOIN pg_class t ON t.oid = c.conrelid
            JOIN pg_namespace n ON n.oid = t.relnamespace
            LEFT JOIN pg_class rc ON rc.oid = c.confrelid
            LEFT JOIN pg_namespace rn ON rn.oid = rc.relnamespace
            WHERE n.nspname = \(schema) AND t.relname = \(table)
            ORDER BY c.conname
            """
        var result: [ConstraintInfo] = []
        let rows = try await client.query(query)
        for try await row in rows {
            let ra = PostgresRandomAccessRow(row)
            let name = try ra["name"].decode(String.self)
            let rawKind = try ra["kind"].decode(String.self)
            let kind: ConstraintInfo.Kind
            switch rawKind {
            case "p": kind = .primaryKey
            case "f": kind = .foreignKey
            case "u": kind = .unique
            case "c": kind = .check
            case "x": kind = .exclude
            default: continue
            }
            let defn = try ra["defn"].decode(String.self)
            let cols = (try? ra["cols"].decode([String].self)) ?? []
            let refTable: String? = try? ra["ref_table"].decode(String?.self) ?? nil
            let refSchema: String? = try? ra["ref_schema"].decode(String?.self) ?? nil
            let refCols = (try? ra["ref_cols"].decode([String]?.self) ?? nil) ?? []
            result.append(ConstraintInfo(
                schema: schema, table: table, name: name, kind: kind,
                definition: defn, columns: cols,
                referencedTable: refTable.flatMap { t in refSchema.map { "\($0).\(t)" } ?? t },
                referencedColumns: refCols
            ))
        }
        return result
    }

    func listForeignKeys(schema: String) async throws -> [ConstraintInfo] {
        guard let client else { throw AppError.notConnected }
        // Schema-wide variant of `listConstraints`, restricted to FOREIGN KEY
        // (`contype = 'f'`). One round trip yields every relationship for the ERD.
        let query: PostgresQuery = """
            SELECT t.relname AS tbl,
                   c.conname AS name,
                   pg_get_constraintdef(c.oid) AS defn,
                   (SELECT ARRAY_AGG(a.attname ORDER BY k.ord)
                      FROM unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord)
                      JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.attnum
                   ) AS cols,
                   rn.nspname AS ref_schema,
                   rc.relname AS ref_table,
                   (SELECT ARRAY_AGG(a.attname ORDER BY k.ord)
                      FROM unnest(COALESCE(c.confkey, '{}'::smallint[])) WITH ORDINALITY AS k(attnum, ord)
                      JOIN pg_attribute a ON a.attrelid = c.confrelid AND a.attnum = k.attnum
                   ) AS ref_cols
            FROM pg_constraint c
            JOIN pg_class t ON t.oid = c.conrelid
            JOIN pg_namespace n ON n.oid = t.relnamespace
            LEFT JOIN pg_class rc ON rc.oid = c.confrelid
            LEFT JOIN pg_namespace rn ON rn.oid = rc.relnamespace
            WHERE c.contype = 'f' AND n.nspname = \(schema)
            ORDER BY t.relname, c.conname
            """
        var result: [ConstraintInfo] = []
        let rows = try await client.query(query)
        for try await row in rows {
            let ra = PostgresRandomAccessRow(row)
            let table = try ra["tbl"].decode(String.self)
            let name = try ra["name"].decode(String.self)
            let defn = try ra["defn"].decode(String.self)
            let cols = (try? ra["cols"].decode([String].self)) ?? []
            let refTable: String? = try? ra["ref_table"].decode(String?.self) ?? nil
            let refSchema: String? = try? ra["ref_schema"].decode(String?.self) ?? nil
            let refCols = (try? ra["ref_cols"].decode([String]?.self) ?? nil) ?? []
            result.append(ConstraintInfo(
                schema: schema, table: table, name: name, kind: .foreignKey,
                definition: defn, columns: cols,
                referencedTable: refTable.flatMap { t in refSchema.map { "\($0).\(t)" } ?? t },
                referencedColumns: refCols
            ))
        }
        return result
    }

    func listTriggers(schema: String, table: String) async throws -> [TriggerInfo] {
        guard let client else { throw AppError.notConnected }
        // `information_schema.triggers` emits one row per fired event; collapse
        // to one row per trigger so users see a single entry for `INSERT OR UPDATE`.
        let query: PostgresQuery = """
            SELECT t.tgname AS name,
                   CASE (t.tgtype::int & 66)
                     WHEN 2 THEN 'BEFORE'
                     WHEN 64 THEN 'INSTEAD OF'
                     ELSE 'AFTER'
                   END AS timing,
                   array_to_string(ARRAY(
                     SELECT e FROM (VALUES
                       (4,  'INSERT'),
                       (8,  'DELETE'),
                       (16, 'UPDATE'),
                       (32, 'TRUNCATE')
                     ) AS v(mask, e)
                     WHERE (t.tgtype::int & v.mask) <> 0
                   ), ' OR ') AS event,
                   pg_get_triggerdef(t.oid, true) AS action,
                   t.tgenabled = 'D' AS disabled
            FROM pg_trigger t
            JOIN pg_class c ON c.oid = t.tgrelid
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE NOT t.tgisinternal
              AND n.nspname = \(schema) AND c.relname = \(table)
            ORDER BY t.tgname
            """
        var result: [TriggerInfo] = []
        let rows = try await client.query(query)
        for try await row in rows {
            let ra = PostgresRandomAccessRow(row)
            let name = try ra["name"].decode(String.self)
            let timing = try ra["timing"].decode(String.self)
            let event = try ra["event"].decode(String.self)
            let action = try ra["action"].decode(String.self)
            let disabled = try ra["disabled"].decode(Bool.self)
            result.append(TriggerInfo(
                schema: schema, table: table, name: name,
                timing: timing, event: event,
                actionStatement: action, isDisabled: disabled
            ))
        }
        return result
    }

    func listPartitions(schema: String, table: String) async throws -> [DBObject] {
        guard let client else { throw AppError.notConnected }
        let query: PostgresQuery = """
            SELECT child_ns.nspname || '.' || child.relname AS name
            FROM pg_inherits ih
            JOIN pg_class parent ON parent.oid = ih.inhparent
            JOIN pg_namespace parent_ns ON parent_ns.oid = parent.relnamespace
            JOIN pg_class child ON child.oid = ih.inhrelid
            JOIN pg_namespace child_ns ON child_ns.oid = child.relnamespace
            WHERE parent_ns.nspname = \(schema) AND parent.relname = \(table)
              AND parent.relkind = 'p'
            ORDER BY child_ns.nspname, child.relname
            """
        return try await fetchNamedObjects(client: client, schema: schema, query: query, type: .table)
    }

    // MARK: - Database-Wide Metadata (Extensions / Roles)

    func listExtensions() async throws -> [ExtensionInfo] {
        guard let client else { throw AppError.notConnected }
        let sql = """
            SELECT e.extname, n.nspname AS schema, e.extversion,
                   ae.default_version, ae.comment
            FROM pg_extension e
            JOIN pg_namespace n ON n.oid = e.extnamespace
            LEFT JOIN pg_available_extensions ae ON ae.name = e.extname
            ORDER BY e.extname
            """
        var result: [ExtensionInfo] = []
        let rows = try await client.query(PostgresQuery(unsafeSQL: sql))
        for try await row in rows {
            let ra = PostgresRandomAccessRow(row)
            let name = try ra["extname"].decode(String.self)
            let schema = try? ra["schema"].decode(String?.self)
            let version = try? ra["extversion"].decode(String?.self)
            let defaultVersion = try? ra["default_version"].decode(String?.self)
            let comment = try? ra["comment"].decode(String?.self)
            result.append(ExtensionInfo(
                name: name, schema: schema ?? nil,
                installedVersion: version ?? nil,
                defaultVersion: defaultVersion ?? nil,
                comment: comment ?? nil
            ))
        }
        return result
    }

    func listAvailableExtensions() async throws -> [ExtensionInfo] {
        guard let client else { throw AppError.notConnected }
        let sql = """
            SELECT name, installed_version, default_version, comment
            FROM pg_available_extensions
            ORDER BY name
            """
        var result: [ExtensionInfo] = []
        let rows = try await client.query(PostgresQuery(unsafeSQL: sql))
        for try await row in rows {
            let ra = PostgresRandomAccessRow(row)
            let name = try ra["name"].decode(String.self)
            let installed = try? ra["installed_version"].decode(String?.self)
            let defaultVersion = try? ra["default_version"].decode(String?.self)
            let comment = try? ra["comment"].decode(String?.self)
            result.append(ExtensionInfo(
                name: name, schema: nil,
                installedVersion: installed ?? nil,
                defaultVersion: defaultVersion ?? nil,
                comment: comment ?? nil
            ))
        }
        return result
    }

    func listRoles() async throws -> [RoleInfo] {
        guard let client else { throw AppError.notConnected }
        let sql = """
            SELECT r.rolname, r.rolsuper, r.rolcanlogin, r.rolcreatedb,
                   r.rolcreaterole, r.rolreplication,
                   to_char(r.rolvaliduntil, 'YYYY-MM-DD HH24:MI:SSOF') AS valid_until,
                   ARRAY(
                       SELECT b.rolname FROM pg_auth_members m
                       JOIN pg_roles b ON b.oid = m.roleid
                       WHERE m.member = r.oid
                       ORDER BY b.rolname
                   ) AS member_of
            FROM pg_roles r
            ORDER BY r.rolname
            """
        var result: [RoleInfo] = []
        let rows = try await client.query(PostgresQuery(unsafeSQL: sql))
        for try await row in rows {
            let ra = PostgresRandomAccessRow(row)
            let name = try ra["rolname"].decode(String.self)
            let isSuper = try ra["rolsuper"].decode(Bool.self)
            let canLogin = try ra["rolcanlogin"].decode(Bool.self)
            let canCreateDB = try ra["rolcreatedb"].decode(Bool.self)
            let canCreateRole = try ra["rolcreaterole"].decode(Bool.self)
            let isReplication = try ra["rolreplication"].decode(Bool.self)
            let validUntil = try? ra["valid_until"].decode(String?.self)
            let memberOf = (try? ra["member_of"].decode([String].self)) ?? []
            result.append(RoleInfo(
                name: name, isSuperuser: isSuper, canLogin: canLogin,
                canCreateDB: canCreateDB, canCreateRole: canCreateRole,
                isReplication: isReplication, memberOf: memberOf,
                validUntil: validUntil ?? nil
            ))
        }
        return result
    }
}
