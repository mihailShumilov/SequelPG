import SwiftUI
import XCTest
@testable import SequelPG

/// Column type display mapping: information_schema's `data_type`/`udt_name`
/// plus the catalog's `formattedType` (pg_catalog.format_type).
final class ColumnTypeDisplayTests: XCTestCase {

    // MARK: - shortTypeName

    func testShortTypeNameKeepsBuiltInAliases() {
        XCTAssertEqual(ColumnInfo.shortTypeName(dataType: "integer", udtName: "int4", formattedType: "integer"), "int4")
        XCTAssertEqual(ColumnInfo.shortTypeName(dataType: "boolean", udtName: "bool", formattedType: "boolean"), "bool")
        XCTAssertEqual(
            ColumnInfo.shortTypeName(
                dataType: "timestamp with time zone",
                udtName: "timestamptz",
                formattedType: "timestamp with time zone"
            ),
            "timestamptz"
        )
        // ColumnInfo built without catalog metadata (mocks, tests) keeps working.
        XCTAssertEqual(ColumnInfo.shortTypeName(dataType: "character varying", udtName: "varchar"), "varchar")
        XCTAssertEqual(ColumnInfo.shortTypeName(dataType: "integer", udtName: "int4"), "int4")
    }

    func testShortTypeNameCarriesBuiltInTypmod() {
        XCTAssertEqual(
            ColumnInfo.shortTypeName(
                dataType: "character varying",
                udtName: "varchar",
                formattedType: "character varying(20)"
            ),
            "varchar(20)"
        )
        XCTAssertEqual(
            ColumnInfo.shortTypeName(dataType: "numeric", udtName: "numeric", formattedType: "numeric(12,4)"),
            "numeric(12,4)"
        )
        XCTAssertEqual(
            ColumnInfo.shortTypeName(dataType: "character", udtName: "bpchar", formattedType: "character(3)"),
            "char(3)"
        )
    }

    func testShortTypeNameShowsRealExtensionType() {
        XCTAssertEqual(
            ColumnInfo.shortTypeName(
                dataType: "USER-DEFINED",
                udtName: "geography",
                formattedType: "geography(Point,4326)"
            ),
            "geography(Point,4326)"
        )
        XCTAssertEqual(
            ColumnInfo.shortTypeName(dataType: "USER-DEFINED", udtName: "mood", formattedType: "mood"),
            "mood"
        )
        XCTAssertEqual(
            ColumnInfo.shortTypeName(dataType: "USER-DEFINED", udtName: "point2", formattedType: "qa.point2"),
            "qa.point2"
        )
        // Without formattedType, fall back to udt_name rather than USER-DEFINED.
        XCTAssertEqual(ColumnInfo.shortTypeName(dataType: "USER-DEFINED", udtName: "geography"), "geography")
    }

    func testShortTypeNamePrefersDomainNameOverBaseType() {
        XCTAssertEqual(
            ColumnInfo.shortTypeName(dataType: "integer", udtName: "int4", formattedType: "qa.positive_int"),
            "qa.positive_int"
        )
    }

    // MARK: - ERD displayType

    func testERDDisplayTypeUsesFormattedType() {
        let geography = ColumnInfo(
            name: "loc",
            ordinalPosition: 1,
            dataType: "USER-DEFINED",
            isNullable: true,
            columnDefault: nil,
            characterMaximumLength: nil,
            udtName: "geography",
            formattedType: "geography(Point,4326)"
        )
        let diagram = ERDDiagram.build(
            schema: "public",
            tables: [DBObject(schema: "public", name: "places", type: .table)],
            columnsByTable: ["places": [geography]],
            foreignKeys: []
        )
        XCTAssertEqual(diagram.node(id: "public.places")?.columns.first?.type, "geography(Point,4326)")
    }

    func testERDDisplayTypeDoesNotDoubleAppendTypmod() {
        let numeric = ColumnInfo(
            name: "amount",
            ordinalPosition: 1,
            dataType: "numeric",
            isNullable: true,
            columnDefault: nil,
            characterMaximumLength: nil,
            numericPrecision: 12,
            numericScale: 4,
            formattedType: "numeric(12,4)"
        )
        let varchar = ColumnInfo(
            name: "label",
            ordinalPosition: 2,
            dataType: "character varying",
            isNullable: true,
            columnDefault: nil,
            characterMaximumLength: 255,
            formattedType: "character varying(255)"
        )
        let diagram = ERDDiagram.build(
            schema: "public",
            tables: [DBObject(schema: "public", name: "t", type: .table)],
            columnsByTable: ["t": [numeric, varchar]],
            foreignKeys: []
        )
        XCTAssertEqual(diagram.node(id: "public.t")?.columns.map(\.type), ["numeric(12,4)", "character varying(255)"])
    }

    // MARK: - isValidTypeName

    func testIsValidTypeNameAcceptsFormattedExtensionTypes() {
        for type in [
            "geography(Point,4326)",
            "public.geography(Point,4326)",
            "mood",
            "qa.mood",
            "point2",
            "qa.positive_int",
            "numeric(12,4)",
            "character varying(20)",
            "timestamp with time zone",
            "text[]",
        ] {
            XCTAssertTrue(isValidTypeName(type), type)
        }
    }

    func testIsValidTypeNameRejectsInjection() {
        for type in [
            "geography(Point,4326); DROP TABLE t",
            "mood;select 1",
            "integer drop table t",
            "USER-DEFINED",
            "",
        ] {
            XCTAssertFalse(isValidTypeName(type), type)
        }
    }

    // MARK: - ColumnTypeCategory / typePillColor

    func testCategoryClassifiesFormattedTypes() {
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: "geography(Point,4326)"), .userDefined)
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: "public.geography(Point,4326)"), .userDefined)
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: "USER-DEFINED", udtName: "geography"), .userDefined)
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: "qa.mood"), .userDefined)
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: "qa.positive_int"), .userDefined)
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: "numeric(12,4)"), .builtin)
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: "character varying(20)"), .builtin)
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: "integer", udtName: "int4"), .builtin)
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: "text[]"), .builtin)
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: "timestamp(3) with time zone"), .temporal)
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: "date"), .temporal)
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: "time without time zone"), .temporal)
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: "jsonb"), .json)
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: nil, udtName: "json"), .json)
        // Empty/unknown input falls back to user-defined (mauve), as before.
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: nil), .userDefined)
        XCTAssertEqual(ColumnTypeCategory.classify(dataType: ""), .userDefined)
    }

    func testTypePillColorClassifiesFormattedTypes() {
        XCTAssertEqual(Theme.typePillColor(dataType: "geography(Point,4326)"), Theme.mauve)
        XCTAssertEqual(Theme.typePillColor(dataType: "qa.mood"), Theme.mauve)
        XCTAssertEqual(Theme.typePillColor(dataType: "numeric(12,4)"), Theme.violet)
        XCTAssertEqual(Theme.typePillColor(dataType: "character varying(20)"), Theme.violet)
        XCTAssertEqual(Theme.typePillColor(dataType: "timestamp(3) with time zone"), Theme.cyan)
        XCTAssertEqual(Theme.typePillColor(dataType: "jsonb"), Theme.amber)
        XCTAssertEqual(Theme.typePillColor(dataType: "USER-DEFINED"), Theme.mauve)
        XCTAssertEqual(Theme.typePillColor(dataType: nil), Theme.mauve)
    }
}
