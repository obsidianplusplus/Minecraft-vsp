#import "ANGLEProgramCache.h"
#import <Foundation/Foundation.h>
@import SQLite3;
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <sys/sysctl.h>
#include <uuid/uuid.h>

typedef void (*BlobSetter)(const void *, ptrdiff_t, const void *, ptrdiff_t);
typedef ptrdiff_t (*BlobGetter)(const void *, ptrdiff_t, void *, ptrdiff_t);

// EGL callbacks can arrive concurrently from render and shader compiler threads.
// All DB access and stats use this lock; no EGL calls are made while holding it.
static pthread_mutex_t cacheLock = PTHREAD_MUTEX_INITIALIZER;
static sqlite3 *cacheDB;
static sqlite3_stmt *reader;
static sqlite3_stmt *writer;
static void *registeredDisplay;
static uint64_t hits, writes, misses;
static const int maxBlobBytes = 4 * 1024 * 1024;

static void logCounters(void) {
    fprintf(stderr, "[angle-cache] hits=%llu misses=%llu writes=%llu\n",
            (unsigned long long)hits, (unsigned long long)misses, (unsigned long long)writes);
}

void vsp_report_angle_cache(void) {
    pthread_mutex_lock(&cacheLock);
    if (cacheDB) logCounters();
    pthread_mutex_unlock(&cacheLock);
}

static ptrdiff_t readBlob(const void *key, ptrdiff_t keySize, void *out, ptrdiff_t capacity) {
    if (!key || keySize <= 0 || keySize > 512 || capacity < 0) return 0;
    pthread_mutex_lock(&cacheLock);
    int size = 0;
    if (reader && sqlite3_bind_blob(reader, 1, key, (int)keySize, SQLITE_STATIC) == SQLITE_OK &&
        sqlite3_step(reader) == SQLITE_ROW) {
        size = sqlite3_column_bytes(reader, 0);
        if (out && size > 0 && size <= capacity) {
            const void *data = sqlite3_column_blob(reader, 0);
            if (data) {
                memcpy(out, data, size);
                if (++hits == 1 || hits % 100 == 0) logCounters();
            } else { size = 0; }
        }
    } else {
        if (++misses == 1 || misses % 100 == 0) logCounters();
    }
    if (reader) {
        sqlite3_reset(reader);
        sqlite3_clear_bindings(reader);
    }
    pthread_mutex_unlock(&cacheLock);
    return size;
}

static int insertBlob(const void *key, int keySize, const void *value, int size) {
    int status = sqlite3_bind_blob(writer, 1, key, keySize, SQLITE_STATIC);
    if (status == SQLITE_OK) status = sqlite3_bind_blob(writer, 2, value, size, SQLITE_STATIC);
    if (status == SQLITE_OK) status = sqlite3_step(writer);
    sqlite3_reset(writer);
    sqlite3_clear_bindings(writer);
    return status;
}

static void writeBlob(const void *key, ptrdiff_t keySize, const void *value, ptrdiff_t size) {
    if (!key || keySize <= 0 || keySize > 512 || !value || size <= 0 || size > maxBlobBytes) return;
    pthread_mutex_lock(&cacheLock);
    if (writer) {
        int status = insertBlob(key, (int)keySize, value, (int)size);
        if (status == SQLITE_FULL) {
            // rowid is insertion order. Evict a batch only when the storage cap is reached.
            sqlite3_exec(cacheDB, "DELETE FROM blobs WHERE rowid IN (SELECT rowid FROM blobs "
                        "ORDER BY rowid LIMIT (SELECT count(*)/4+1 FROM blobs))", NULL, NULL, NULL);
            status = insertBlob(key, (int)keySize, value, (int)size);
        }
        if (status == SQLITE_DONE && (++writes == 1 || writes % 100 == 0)) logCounters();
    }
    pthread_mutex_unlock(&cacheLock);
}

static NSString *rendererUUID(void) {
    // Match this app's loaded GLES implementation, not its wrapper's marketing version.
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *path = _dyld_get_image_name(i);
        if (!path || !strstr(path, "/libGLESv2.framework/libGLESv2")) continue;
        const struct mach_header_64 *header = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!header || header->magic != MH_MAGIC_64) continue;
        const uint8_t *cursor = (const uint8_t *)(header + 1);
        const uint8_t *end = cursor + header->sizeofcmds;
        for (uint32_t j = 0; j < header->ncmds && end - cursor >= (ptrdiff_t)sizeof(struct load_command); j++) {
            const struct load_command *command = (const struct load_command *)cursor;
            if (command->cmdsize < sizeof(*command) || command->cmdsize > end - cursor) break;
            if (command->cmd == LC_UUID && command->cmdsize >= sizeof(struct uuid_command)) {
                uuid_string_t uuid;
                uuid_unparse_lower(((const struct uuid_command *)command)->uuid, uuid);
                return [NSString stringWithUTF8String:uuid];
            }
            cursor += command->cmdsize;
        }
    }
    return nil;
}

static BOOL openCache(NSString *dbPath, NSString *fingerprint) {
    if (sqlite3_open_v2(dbPath.fileSystemRepresentation, &cacheDB,
                        SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, NULL) != SQLITE_OK) return NO;
    // Main file is capped at 32 MiB. WAL checkpoints avoid a durable flush per shader,
    // with at most one bounded insert/eviction in flight on this private connection.
    const char *schema = "PRAGMA page_size=4096; PRAGMA max_page_count=8192; PRAGMA journal_mode=WAL;"
        "PRAGMA synchronous=NORMAL; PRAGMA wal_autocheckpoint=64; PRAGMA journal_size_limit=2097152;"
        "CREATE TABLE IF NOT EXISTS blobs(k BLOB NOT NULL UNIQUE, v BLOB NOT NULL);"
        "CREATE TABLE IF NOT EXISTS driver(id INTEGER PRIMARY KEY CHECK(id=1), ver TEXT NOT NULL);";
    if (sqlite3_exec(cacheDB, schema, NULL, NULL, NULL) != SQLITE_OK) return NO;
    // Invalidate all entries atomically on an OS build, GPU backend or cache-format change.
    char *invalidate = sqlite3_mprintf("BEGIN IMMEDIATE; DELETE FROM blobs WHERE NOT EXISTS "
        "(SELECT 1 FROM driver WHERE id=1 AND ver=%Q); INSERT OR REPLACE INTO driver VALUES(1,%Q); COMMIT;",
        fingerprint.UTF8String, fingerprint.UTF8String);
    if (!invalidate) return NO;
    int status = sqlite3_exec(cacheDB, invalidate, NULL, NULL, NULL);
    sqlite3_free(invalidate);
    return status == SQLITE_OK &&
           sqlite3_prepare_v2(cacheDB, "SELECT v FROM blobs WHERE k=?1", -1, &reader, NULL) == SQLITE_OK &&
           sqlite3_prepare_v2(cacheDB, "INSERT OR REPLACE INTO blobs(k,v) VALUES(?1,?2)", -1, &writer, NULL) == SQLITE_OK;
}

static void closeCache(void) {
    sqlite3_finalize(reader); reader = NULL;
    sqlite3_finalize(writer); writer = NULL;
    sqlite3_close(cacheDB); cacheDB = NULL;
}

void vsp_register_angle_cache(void) {
    @autoreleasepool {
        // The host calls this on its one lifecycle thread, after Graphics has initialized EGL.
        if (registeredDisplay) return;
        NSBundle *app = NSBundle.mainBundle;
        NSString *eglPath = [app.privateFrameworksPath stringByAppendingPathComponent:@"libEGL.framework/libEGL"];
        if (!eglPath) return;
        void *egl = dlopen(eglPath.fileSystemRepresentation, RTLD_NOW | RTLD_NOLOAD | RTLD_LOCAL);
        if (!egl) { fprintf(stderr, "[angle-cache] EGL has not been loaded\n"); return; }
        void *(*displayFor)(unsigned, void *, const int32_t *) = dlsym(egl, "eglGetPlatformDisplayEXT");
        const char *(*query)(void *, int32_t) = dlsym(egl, "eglQueryString");
        void (*install)(void *, BlobSetter, BlobGetter) = dlsym(egl, "eglSetBlobCacheFuncsANDROID");
        int (*getError)(void) = dlsym(egl, "eglGetError");
        const int32_t metal[] = { 0x3203, 0x3489, 0x3038 }; // ANGLE_TYPE, METAL, EGL_NONE
        void *display = displayFor ? displayFor(0x3202, NULL, metal) : NULL;
        const char *extensions = display && query ? query(display, 0x3055) : NULL; // EGL_EXTENSIONS
        if (!extensions || !strstr(extensions, "EGL_ANDROID_blob_cache") || !install || !getError) {
            fprintf(stderr, "[angle-cache] extension unavailable\n");
            dlclose(egl);
            return;
        }
        NSString *renderer = rendererUUID();
        char os[128] = {0}, machine[128] = {0};
        size_t osSize = sizeof(os), machineSize = sizeof(machine);
        if (!renderer || sysctlbyname("kern.osversion", os, &osSize, NULL, 0) ||
            sysctlbyname("hw.machine", machine, &machineSize, NULL, 0)) { dlclose(egl); return; }
        NSString *fingerprint = [NSString stringWithFormat:@"1/%s/%s/%@", os, machine, renderer];
        NSURL *parent = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
        NSURL *dir = [parent URLByAppendingPathComponent:@"MinecraftGraphics" isDirectory:YES];
        BOOL available = dir && [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES
                                                                        attributes:nil error:nil];
        if (available) {
            NSString *path = [dir URLByAppendingPathComponent:@"programs.sqlite"].path;
            available = openCache(path, fingerprint);
        }
        if (available) {
            getError(); // report the result of this registration only
            install(display, writeBlob, readBlob);
            if (getError() == 0x3000) {
                registeredDisplay = display;
                fprintf(stderr, "[angle-cache] callbacks registered, SQLite cap 32 MiB\n");
            }
        }
        if (!registeredDisplay) { closeCache(); fprintf(stderr, "[angle-cache] not registered\n"); }
        dlclose(egl);
    }
}
