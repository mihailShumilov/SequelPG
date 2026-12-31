import Foundation

/// Column metadata: information_schema-style fields plus the catalog's
/// formatted type. `dataType` stays the information_schema `data_type`
/// (e.g. "integer", "character varying", "USER-DEFINED" for extension types);
/// `formattedType` is `pg_catalog.format_type(atttypid, atttypmod)`, which
/// carries the typmod and the real name of extension/domain/composite types
/// (e.g. "geography(Point,4326)", "numeric(12,4)", "mood", "qa.point2").
struct ColumnInfo: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let ordinalPosition: Int
    let dataType: String
    let isNullable: Bool
    let columnDefault: String?
    let characterMaximumLength: Int?
    let isPrimaryKey: Bool
    let udtName: String?
    let numericPrecision: Int?
    let numericScale: Int?
    let isIdentity: Bool
    let identityGeneration: String?
    /// Real type from pg_catalog.format_type, including typmod and the type's
    /// own name for extension/domain/composite types. Falls back to `dataType`
    /// when constructed without catalog metadata (mocks, tests).
    let formattedType: String
    /// The column's type OID (`pg_attribute.atttypid`), when read from the catalog.
    let typeOID: Int?

    init(
        name: String,
        ordinalPosition: Int,
        dataType: String,
        isNullable: Bool,
        columnDefault: String?,
        characterMaximumLength: Int?,
        isPrimaryKey: Bool = false,
        udtName: String? = nil,
        numericPrecision: Int? = nil,
        numericScale: Int? = nil,
        isIdentity: Bool = false,
        identityGeneration: String? = nil,
        formattedType: String? = nil,
        typeOID: Int? = nil
    ) {
        self.id = "\(ordinalPosition)_\(name)"
        self.name = name
        self.ordinalPosition = ordinalPosition
        self.dataType = dataType
        self.isNullable = isNullable
        self.columnDefault = columnDefault
        self.characterMaximumLength = characterMaximumLength
        self.isPrimaryKey = isPrimaryKey
        self.udtName = udtName
        self.numericPrecision = numericPrecision
        self.numericScale = numericScale
        self.isIdentity = isIdentity
        self.identityGeneration = identityGeneration
        self.formattedType = formattedType ?? dataType
        self.typeOID = typeOID
    }
}
