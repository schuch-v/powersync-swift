#include <sqlite3.h>

int sqlite3_powersync_init(sqlite3 *db, char **error, const sqlite3_api_routines *api);

static inline int powersync_register_extension(void) {
    // SQLite calls the entry point with its API table when opening each connection.
    return sqlite3_auto_extension((void (*)(void))sqlite3_powersync_init);
}
