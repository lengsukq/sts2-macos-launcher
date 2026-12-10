#define _DARWIN_C_SOURCE 1

#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

struct hostfxr_initialize_parameters {
    size_t size;
    const char *host_path;
    const char *dotnet_root;
};

typedef void *hostfxr_handle;
typedef int32_t (*hostfxr_initialize_for_dotnet_command_line_fn)(
    int argc,
    const char **argv,
    const struct hostfxr_initialize_parameters *parameters,
    hostfxr_handle *host_context_handle
);
typedef int32_t (*hostfxr_run_app_fn)(const hostfxr_handle host_context_handle);
typedef int32_t (*hostfxr_close_fn)(const hostfxr_handle host_context_handle);

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "Usage: sts2-dotnet-runner <libhostfxr.dylib> <app.dll> [args...]\n");
        return 2;
    }

    const char *hostfxr_path = argv[1];
    void *fxr = dlopen(hostfxr_path, RTLD_NOW | RTLD_LOCAL);
    if (fxr == NULL) {
        fprintf(stderr, "[sts2-dotnet-runner] dlopen failed for %s: %s\n", hostfxr_path, dlerror());
        return 3;
    }

    hostfxr_initialize_for_dotnet_command_line_fn init_fn =
        (hostfxr_initialize_for_dotnet_command_line_fn)dlsym(fxr, "hostfxr_initialize_for_dotnet_command_line");
    hostfxr_run_app_fn run_fn =
        (hostfxr_run_app_fn)dlsym(fxr, "hostfxr_run_app");
    hostfxr_close_fn close_fn =
        (hostfxr_close_fn)dlsym(fxr, "hostfxr_close");

    if (init_fn == NULL || run_fn == NULL || close_fn == NULL) {
        fprintf(stderr, "[sts2-dotnet-runner] Missing required hostfxr entry points in %s\n", hostfxr_path);
        dlclose(fxr);
        return 4;
    }

    hostfxr_handle handle = NULL;
    int app_argc = argc - 2;
    const char **app_argv = (const char **)&argv[2];

    int32_t init_rc = init_fn(app_argc, app_argv, NULL, &handle);
    if (handle == NULL || (init_rc != 0 && init_rc != 1 && init_rc != 2)) {
        fprintf(stderr, "[sts2-dotnet-runner] hostfxr_initialize_for_dotnet_command_line failed: 0x%x\n", init_rc);
        if (handle != NULL) {
            close_fn(handle);
        }
        dlclose(fxr);
        return 5;
    }

    int32_t exit_code = run_fn(handle);
    close_fn(handle);
    dlclose(fxr);
    return exit_code;
}
