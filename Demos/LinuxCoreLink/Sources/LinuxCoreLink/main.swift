import CSQLite
import PowerSyncLinuxCore

func sqliteError(_ database: OpaquePointer?, code: Int32) -> String {
    String(cString: database.map { sqlite3_errmsg($0) } ?? sqlite3_errstr(code))
}

func withInMemoryDatabase(_ body: (OpaquePointer) -> Void) {
    var database: OpaquePointer?
    let result = sqlite3_open(":memory:", &database)
    guard result == SQLITE_OK, let connection = database else {
        preconditionFailure("sqlite3_open: \(sqliteError(database, code: result))")
    }
    defer {
        let closeResult = sqlite3_close(connection)
        precondition(closeResult == SQLITE_OK, "sqlite3_close: \(sqliteError(nil, code: closeResult))")
    }
    body(connection)
}

let versionSQL = "SELECT powersync_rs_version()"
let expectedVersion = "0.5.5/06ed37df"

withInMemoryDatabase { database in
    var statement: OpaquePointer?
    let result = sqlite3_prepare_v2(database, versionSQL, -1, &statement, nil)
    defer { sqlite3_finalize(statement) }
    precondition(
        result == SQLITE_ERROR
            && sqliteError(database, code: result) == "no such function: powersync_rs_version",
        "Expected powersync_rs_version() to be absent before registration"
    )
}

let registerResult = powersync_register_extension()
precondition(
    registerResult == SQLITE_OK, "sqlite3_auto_extension: \(sqliteError(nil, code: registerResult))"
)

withInMemoryDatabase { database in
    var statement: OpaquePointer?
    let prepareResult = sqlite3_prepare_v2(database, versionSQL, -1, &statement, nil)
    precondition(
        prepareResult == SQLITE_OK, "sqlite3_prepare_v2: \(sqliteError(database, code: prepareResult))"
    )
    defer { sqlite3_finalize(statement) }

    let stepResult = sqlite3_step(statement)
    precondition(stepResult == SQLITE_ROW, "sqlite3_step: \(sqliteError(database, code: stepResult))")
    precondition(sqlite3_column_type(statement, 0) == SQLITE_TEXT, "Expected a text PowerSync version")
    let version = String(cString: sqlite3_column_text(statement, 0))
    precondition(version == expectedVersion, "Expected \(expectedVersion), received \(version)")
    let endResult = sqlite3_step(statement)
    precondition(endResult == SQLITE_DONE, "Expected exactly one result row")
    let sqliteVersion = String(cString: sqlite3_libversion())
    print("SQLite \(sqliteVersion): powersync_rs_version() = \(version)")
}
