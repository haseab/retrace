// Compile against the application's SQLCipher. Never load a dylib or link system SQLite.
#define VEC1_STATIC
#define sqlite3_extension_init retrace_vec1_init
#include "vec1.inc"
#include "include/CVec1.h"

// Float16 blobs need not be aligned. Reject corrupt rows and zero vectors before
// they reach the cosine quantizer. No model data or SQL crosses a process boundary.
static void expandHalf(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
    if (sqlite3_value_bytes(argv[0]) != 512) return;
    const void *bytes = sqlite3_value_blob(argv[0]);
    if (!bytes) return;
    __fp16 halves[256];
    memcpy(halves, bytes, sizeof(halves));
    float vector[256], sum = 0;
    for (int i = 0; i < 256; i++) {
        vector[i] = halves[i];
        sum += vector[i] * vector[i];
    }
    if (!(sum > 0) || !isfinite(sum)) return;
    float scale = 1.0f / sqrtf(sum);
    for (int i = 0; i < 256; i++) vector[i] *= scale;
    sqlite3_result_blob(ctx, vector, sizeof(vector), SQLITE_TRANSIENT);
}

int retrace_register_vec1(sqlite3 *db) {
    int rc = retrace_vec1_init(db, NULL, NULL);
    if (rc != SQLITE_OK) return rc;
    return sqlite3_create_function(db, "retrace_f32", 1,
        SQLITE_UTF8 | SQLITE_DETERMINISTIC | SQLITE_INNOCUOUS, NULL, expandHalf, NULL, NULL);
}
