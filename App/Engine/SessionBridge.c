#include "EngineBridge.h"
#include <dlfcn.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static pthread_mutex_t sessionLock = PTHREAD_MUTEX_INITIALIZER;
static kl_msa_session_t activeSession;
static char publicClientID[64];
static enum { NO_SESSION, MICROSOFT, OFFLINE_OWNED, OFFLINE_DEMO } sessionMode;

static void reset_session_locked(void) {
    memset_s(&activeSession, sizeof activeSession, 0, sizeof activeSession);
    memset_s(publicClientID, sizeof publicClientID, 0, sizeof publicClientID);
    sessionMode = NO_SESSION;
}

static int fits(const char *value, size_t capacity) {
    return value && value[0] && strlen(value) < capacity;
}

int vsp_set_session(const char *name, const char *uuid, const char *xuid,
                    const char *token, const char *clientID) {
    pthread_mutex_lock(&sessionLock);
    reset_session_locked();
    int valid = fits(name, sizeof activeSession.name) && fits(uuid, sizeof activeSession.uuid)
        && xuid && strlen(xuid) < sizeof activeSession.xuid && fits(token, sizeof activeSession.token)
        && fits(clientID, sizeof publicClientID);
    if (valid) {
        strlcpy(activeSession.name, name, sizeof activeSession.name);
        strlcpy(activeSession.uuid, uuid, sizeof activeSession.uuid);
        strlcpy(activeSession.xuid, xuid, sizeof activeSession.xuid);
        strlcpy(activeSession.token, token, sizeof activeSession.token);
        strlcpy(publicClientID, clientID, sizeof publicClientID);
        sessionMode = MICROSOFT;
    }
    pthread_mutex_unlock(&sessionLock);
    return valid;
}

int vsp_set_offline_session(const char *name, const char *uuid, int demo) {
    pthread_mutex_lock(&sessionLock);
    reset_session_locked();
    int valid = (demo == 0 || demo == 1) && fits(name, sizeof activeSession.name)
        && strcspn(name, "\r\n\t") == strlen(name) && fits(uuid, sizeof activeSession.uuid);
    size_t digits = 0;
    if (valid) {
        size_t length = strlen(uuid);
        valid = length == 32 || length == 36;
        for (size_t i = 0; valid && i < length; ++i) {
            if (length == 36 && (i == 8 || i == 13 || i == 18 || i == 23))
                valid = uuid[i] == '-';
            else if (strchr("0123456789abcdefABCDEF", uuid[i]))
                ++digits;
            else
                valid = 0;
        }
        valid = valid && digits == 32;
    }
    if (valid) {
        strlcpy(activeSession.name, name, sizeof activeSession.name);
        strlcpy(activeSession.uuid, uuid, sizeof activeSession.uuid);
        sessionMode = demo ? OFFLINE_DEMO : OFFLINE_OWNED;
    }
    pthread_mutex_unlock(&sessionLock);
    return valid;
}

int vsp_offline_session(const char *tree, kl_msa_session_t *out, int *demo) {
    if (!tree || strcmp(tree, "vivecraft")) return 0;
    pthread_mutex_lock(&sessionLock);
    int offline = sessionMode == OFFLINE_OWNED || sessionMode == OFFLINE_DEMO;
    if (offline && out) *out = activeSession;
    if (demo) *demo = sessionMode == OFFLINE_DEMO;
    pthread_mutex_unlock(&sessionLock);
    return offline;
}

int kl_msa_session(const char *tree, kl_msa_session_t *out) {
    if (!out || !tree || strcmp(tree, "vivecraft")) return 1;
    pthread_mutex_lock(&sessionLock);
    int online = sessionMode == MICROSOFT;
    if (online) *out = activeSession;
    else memset(out, 0, sizeof *out);
    pthread_mutex_unlock(&sessionLock);
    return online ? 0 : 1;
}

int kl_ownership_allows_launch(const char *tree) {
    pthread_mutex_lock(&sessionLock);
    int authorized = tree && !strcmp(tree, "vivecraft")
        && (sessionMode == MICROSOFT || sessionMode == OFFLINE_OWNED);
    pthread_mutex_unlock(&sessionLock);
    return authorized;
}

// A launch's session remains fixed until the game thread has returned.
const char *vsp_public_client_id(void) { return publicClientID; }

void vsp_clear_session(void) {
    pthread_mutex_lock(&sessionLock);
    reset_session_locked();
    pthread_mutex_unlock(&sessionLock);
}

// Layout from the Graal Native Image C API used by the signed game libraries.
// Request the version 1 reservation field. Leave all later ABI fields at zero.
typedef struct {
    int version;
    uintptr_t reserved_address_space_size;
    const char *auxiliary_image_path;
    uintptr_t auxiliary_image_reserved_space_size;
    int reserved_argc;
    char **reserved_argv;
    int pkey;
    char reserved_flags[3];
} vsp_graal_params_t;

typedef struct graal_isolate graal_isolate_t;
typedef struct graal_thread graal_thread_t;
typedef int (*vsp_create_isolate_t)(vsp_graal_params_t *, graal_isolate_t **, graal_thread_t **);
typedef int (*vsp_tear_down_isolate_t)(graal_thread_t *);

static long long virtual_bytes(void) {
    mach_task_basic_info_data_t info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) != KERN_SUCCESS)
        return -1;
    return (long long)info.virtual_size;
}

vsp_runtime_check_result_t vsp_check_runtime(const char *image_path) {
    vsp_runtime_check_result_t result = {
        .status = VSP_RUNTIME_OPEN_FAILED, .virtual_growth_mib = -1, .virtual_release_mib = -1
    };
    if (!image_path || !image_path[0]) return result;
    void *image = dlopen(image_path, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST);
    if (!image) return result;

    vsp_create_isolate_t create = (vsp_create_isolate_t)dlsym(image, "graal_create_isolate");
    vsp_tear_down_isolate_t tear_down = (vsp_tear_down_isolate_t)dlsym(image, "graal_tear_down_isolate");
    if (create && tear_down) {
        vsp_graal_params_t params = {.version = 1, .reserved_address_space_size = UINT64_C(4) << 30};
        graal_thread_t *thread = NULL;
        long long before = virtual_bytes();
        result.error_code = create(&params, NULL, &thread);
        if (result.error_code == 0) {
            long long active = virtual_bytes();
            result.error_code = thread ? tear_down(thread) : -1;
            long long after = virtual_bytes();
            if (before >= 0 && active >= 0) result.virtual_growth_mib = (active - before) / (1 << 20);
            if (active >= 0 && after >= 0) result.virtual_release_mib = (active - after) / (1 << 20);
            if (result.error_code != 0) {
                // The isolate can still own threads. Keep their code mapped until process exit.
                result.status = VSP_RUNTIME_TEARDOWN_FAILED;
                result.image_loaded = 1;
                return result;
            }
            result.status = VSP_RUNTIME_READY;
        } else {
            result.status = VSP_RUNTIME_CREATE_FAILED;
        }
    } else {
        result.status = VSP_RUNTIME_API_MISSING;
    }

    dlclose(image);
    // dyld can retain a native image after its last handle is closed. Enforce
    // the host's version rule only when that image is actually still mapped.
    void *resident = dlopen(image_path, RTLD_NOLOAD | RTLD_NOW | RTLD_LOCAL);
    if (resident) {
        result.image_loaded = 1;
        dlclose(resident);
    }
    return result;
}

void vsp_log_runtime_check(const char *version, const char *status) {
    fprintf(stdout, "[Minecraft-vsp] runtime-check %s %s\n", version, status);
    fflush(stdout);
}
