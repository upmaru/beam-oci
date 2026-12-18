#include <dlfcn.h>
#include <erl_nif.h>
#include <string.h>

typedef const char *(*sodium_version_fn)(void);

static ERL_NIF_TERM load_libsodium_version(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    (void)argv;

    const char *candidates[] = {"libsodium.so", "libsodium.so.26", "libsodium.so.23", NULL};
    void *handle = NULL;
    const char *last_err = "dlopen failed";

    for (int i = 0; candidates[i] != NULL; i++) {
        dlerror();
        handle = dlopen(candidates[i], RTLD_NOW | RTLD_LOCAL);
        if (handle != NULL) {
            break;
        }
        const char *err = dlerror();
        if (err != NULL) {
            last_err = err;
        }
    }

    if (handle == NULL) {
        return enif_make_tuple2(
            env,
            enif_make_atom(env, "error"),
            enif_make_string(env, last_err, ERL_NIF_LATIN1)
        );
    }

    dlerror();
    sodium_version_fn version_fn = (sodium_version_fn)dlsym(handle, "sodium_version_string");
    const char *sym_err = dlerror();
    if (sym_err != NULL || version_fn == NULL) {
        dlclose(handle);
        return enif_make_tuple2(
            env,
            enif_make_atom(env, "error"),
            enif_make_string(env, sym_err ? sym_err : "missing sodium_version_string", ERL_NIF_LATIN1)
        );
    }

    const char *vsn = version_fn();
    ERL_NIF_TERM bin;
    size_t len = vsn ? strlen(vsn) : 0;
    unsigned char *buf = enif_make_new_binary(env, len, &bin);
    if (len > 0) {
        memcpy(buf, vsn, len);
    }

    dlclose(handle);
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), bin);
}

static ErlNifFunc nif_funcs[] = {
    {"load_libsodium_version", 0, load_libsodium_version, 0}
};

ERL_NIF_INIT(Elixir.FixtureApp.SodiumProbe, nif_funcs, NULL, NULL, NULL, NULL)
