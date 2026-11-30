#pragma once
#include <sqlite3.h>

// Swift cannot call sqlite3_db_config's variadic API.
static inline int switch_sqlite_reset_database(sqlite3 *db, int enabled) {
    return sqlite3_db_config(db, SQLITE_DBCONFIG_RESET_DATABASE, enabled, (int *)0);
}
