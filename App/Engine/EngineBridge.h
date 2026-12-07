#import "ANGLEProgramCache.h"
#import "kl_app.h"
#import "kl_mono.h"
#import "MCAudioOpenAL.h"

// The game thread reads a fixed-size copy, replaced before each session.
int vsp_set_session(const char *name, const char *uuid, const char *xuid, const char *token, const char *clientID);
// demo = 1 selects Minecraft's original limited trial. The launcher passes 0
// only from a Java entitlement previously verified and saved in its Keychain.
int vsp_set_offline_session(const char *name, const char *uuid, int demo);
void vsp_clear_session(void);

typedef enum {
    VSP_RUNTIME_READY,
    VSP_RUNTIME_OPEN_FAILED,
    VSP_RUNTIME_API_MISSING,
    VSP_RUNTIME_CREATE_FAILED,
    VSP_RUNTIME_TEARDOWN_FAILED
} vsp_runtime_check_status_t;

typedef struct {
    vsp_runtime_check_status_t status;
    int error_code;
    int image_loaded;
    long long virtual_growth_mib;
    long long virtual_release_mib;
} vsp_runtime_check_result_t;

vsp_runtime_check_result_t vsp_check_runtime(const char *image_path);
void vsp_log_runtime_check(const char *version, const char *status);

void vsp_insert_character(unsigned int codepoint);
