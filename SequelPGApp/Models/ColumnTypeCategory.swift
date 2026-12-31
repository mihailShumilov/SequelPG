import Foundation

/// Broad category of a PostgreSQL column type, shared by display decorations
/// (type pill colors and the like) so type names are matched in one place.
enum ColumnTypeCategory: Equatable, Sendable {
    /// `json` / `jsonb`.
    case json
    /// `date`, `time`, `timetz`, `timestamp`, `timestamptz`, with or without a typmod.
    case temporal
    /// A built-in PostgreSQL type.
    case builtin
    /// Extension, domain, enum, composite or otherwise user-defined type — also
    /// the fallback for unknown or empty type strings.
    case userDefined

    /// Classifies a column from its information_schema `data_type` / `udt_name`
    /// and/or a catalog-formatted type (`pg_catalog.format_type`, e.g.
    /// "geography(Point,4326)" or "numeric(12,4)"). Type names are normalized
    /// before matching: lowercased, trimmed, and their schema prefix, typmod and
    /// array suffix removed.
    static func classify(dataType: String?, udtName: String? = nil) -> ColumnTypeCategory {
        let names = [normalizedBaseName(dataType), normalizedBaseName(udtName)].filter { !$0.isEmpty }
        if names.contains(where: jsonTypeNames.contains) { return .json }
        if names.contains(where: temporalTypeNames.contains) { return .temporal }
        if names.contains("user-defined") { return .userDefined }
        if names.contains(where: builtinTypeNames.contains) { return .builtin }
        return .userDefined
    }

    /// "character varying(20)" → "character varying", "qa.point2" → "point2",
    /// "integer[]" → "integer", "timestamp(3) with time zone" → "timestamp",
    /// "USER-DEFINED" → "user-defined".
    private static func normalizedBaseName(_ raw: String?) -> String {
        var name = (raw ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        if let paren = name.firstIndex(of: "(") {
            name = String(name[..<paren])
        }
        while name.hasSuffix("[]") {
            name.removeLast(2)
        }
        if let dot = name.lastIndex(of: ".") {
            name = String(name[name.index(after: dot)...])
        }
        return name.trimmingCharacters(in: .whitespaces)
    }

    private static let jsonTypeNames: Set<String> = [
        "json", "jsonb",
    ]

    private static let temporalTypeNames: Set<String> = [
        "date", "time", "timetz", "timestamp", "timestamptz",
        "time without time zone", "time with time zone",
        "timestamp without time zone", "timestamp with time zone",
    ]

    private static let builtinTypeNames: Set<String> = [
        "uuid", "text", "varchar", "char", "bpchar", "character", "character varying",
        "int2", "int4", "int8", "bool", "boolean", "smallint", "integer", "bigint",
        "numeric", "decimal", "real", "double precision", "float4", "float8",
        "bytea", "money", "interval", "bit", "bit varying", "xml", "inet", "cidr",
        "macaddr", "macaddr8", "tsvector", "tsquery", "point", "line", "box", "path",
        "polygon", "circle",
    ]
}
