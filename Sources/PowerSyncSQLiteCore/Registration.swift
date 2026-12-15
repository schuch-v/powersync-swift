import PowerSyncLinuxCore

/// Registers the PowerSync extension for SQLite connections opened after this call.
///
/// Returns a SQLite result code (`SQLITE_OK` on success). The caller must open
/// connections through the same SQLite library that the registration uses.
public func registerPowerSyncCore() -> Int32 {
    powersync_register_extension()
}
