/*
 * sheng-dpms — set DPMS on/off through the compositor's org_kde_kwin_dpms
 * protocol without kscreen-doctor.
 *
 * Why: kylin-wlcom takes ~500 ms to actually apply a DPMS-off (measured), and
 * kscreen-doctor adds ~300-400 ms of Qt startup on top.  When a stray touch
 * event un-blanks the panel right after we blanked it, that latency is exactly
 * the visible "flash".  This helper talks the protocol directly: ~15-60 ms per
 * call, and it is the blanking path used by sheng-screen-toggle.
 *
 * The image ships libwayland-client.so.0 but no wayland headers (no -dev
 * package), and the generated inline helpers (wl_display_get_registry,
 * wl_registry_bind, ...) are not library symbols.  So everything is
 * dlopen()/dlsym()'d and requests are marshalled by hand with
 * wl_proxy_marshal_array_flags().
 *
 * Build (on the target, aarch64):   gcc -O2 -o sheng-dpms sheng-dpms.c
 * usage:                            sheng-dpms on|off     (exit 0 = flushed)
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* ---- minimal public ABI (wayland-util.h / wayland-client-core.h) ---- */
struct wl_message {
    const char *name;
    const char *signature;
    const struct wl_interface **types;
};
struct wl_interface {
    const char *name;
    int version;
    int method_count;
    const struct wl_message *methods;
    int event_count;
    const struct wl_message *events;
};
union wl_argument {
    int32_t i;
    uint32_t u;
    int32_t f;
    const char *s;
    void *o;
    uint32_t n;
    void *a;
    int32_t h;
};
struct wl_registry_listener {
    void (*global)(void *data, void *registry, uint32_t name,
                   const char *interface, uint32_t version);
    void (*global_remove)(void *data, void *registry, uint32_t name);
};

/* org_kde_kwin_dpms */
static const struct wl_message dpms_requests[] = {
    { "set", "u", NULL },
    { "destroy", "", NULL },
};
static const struct wl_message dpms_events[] = {
    { "supported", "i", NULL },
    { "mode", "u", NULL },
};
static const struct wl_interface dpms_interface = {
    "org_kde_kwin_dpms", 2, 2, dpms_requests, 2, dpms_events,
};

/* org_kde_kwin_dpms_manager: get_dpms(new_id org_kde_kwin_dpms, wl_output) */
static const struct wl_interface *get_dpms_types[2];   /* [1] resolved at runtime */
static const struct wl_message mgr_requests[] = {
    { "get_dpms", "no", get_dpms_types },
};
static const struct wl_interface mgr_interface = {
    "org_kde_kwin_dpms_manager", 1, 1, mgr_requests, 0, NULL,
};

/* ---- libwayland-client entry points ---- */
static void *(*p_wl_display_connect)(const char *);
static int (*p_wl_display_roundtrip)(void *);
static int (*p_wl_display_flush)(void *);
static void (*p_wl_display_disconnect)(void *);
static void *(*p_wl_proxy_marshal_array_flags)(void *, uint32_t, const struct wl_interface *,
                                               uint32_t, uint32_t, union wl_argument *);
static int (*p_wl_proxy_add_listener)(void *, void (**)(void), void *);
static const struct wl_interface *wl_registry_iface;
static const struct wl_interface *wl_output_iface;

#define MAX_OUT 8
static uint32_t out_names[MAX_OUT];
static int n_outputs;
static uint32_t mgr_name;

static void on_global(void *data, void *registry, uint32_t name,
                      const char *interface, uint32_t version)
{
    (void)data; (void)registry; (void)version;
    if (!strcmp(interface, "org_kde_kwin_dpms_manager")) {
        mgr_name = name;
    } else if (!strcmp(interface, "wl_output") && n_outputs < MAX_OUT) {
        out_names[n_outputs++] = name;
    }
}

static void on_global_remove(void *data, void *registry, uint32_t name)
{
    (void)data; (void)registry; (void)name;
}

/* wl_display.get_registry() is a static-inline in the generated header, so we
 * marshal it ourselves: opcode 1, new_id wl_registry. */
static void *display_get_registry(void *display)
{
    union wl_argument args[1];
    args[0].n = 0;
    return p_wl_proxy_marshal_array_flags(display, 1, wl_registry_iface, 1, 0, args);
}

/* wl_registry.bind(): opcode 0, signature "usun" */
static void *registry_bind(void *registry, uint32_t name,
                           const struct wl_interface *iface, uint32_t version)
{
    union wl_argument args[4];
    args[0].u = name;
    args[1].s = iface->name;
    args[2].u = version;
    args[3].n = 0;
    return p_wl_proxy_marshal_array_flags(registry, 0, iface, version, 0, args);
}

int main(int argc, char **argv)
{
    /* 0 = On, 1 = Standby, 2 = Suspend, 3 = Off (org_kde_kwin_dpms) */
    int level = -1;
    if (argc >= 2) {
        if (!strcmp(argv[1], "on")) level = 0;
        else if (!strcmp(argv[1], "standby")) level = 1;
        else if (!strcmp(argv[1], "suspend")) level = 2;
        else if (!strcmp(argv[1], "off")) level = 3;
    }
    if (level < 0) {
        fprintf(stderr, "usage: %s on|standby|suspend|off\n", argv[0]);
        return 2;
    }
    const uint32_t mode = (uint32_t)level;

    void *lib = dlopen("libwayland-client.so.0", RTLD_NOW);
    if (!lib) {
        fprintf(stderr, "dlopen: %s\n", dlerror());
        return 3;
    }
#define SYM(dst, name)                                                     \
    do {                                                                   \
        *(void **)(&dst) = dlsym(lib, name);                               \
        if (!dst) { fprintf(stderr, "dlsym %s failed\n", name); return 4; } \
    } while (0)
    SYM(p_wl_display_connect, "wl_display_connect");
    SYM(p_wl_display_roundtrip, "wl_display_roundtrip");
    SYM(p_wl_display_flush, "wl_display_flush");
    SYM(p_wl_display_disconnect, "wl_display_disconnect");
    SYM(p_wl_proxy_marshal_array_flags, "wl_proxy_marshal_array_flags");
    SYM(p_wl_proxy_add_listener, "wl_proxy_add_listener");
    *(void **)(&wl_registry_iface) = dlsym(lib, "wl_registry_interface");
    *(void **)(&wl_output_iface) = dlsym(lib, "wl_output_interface");
    if (!wl_registry_iface || !wl_output_iface) {
        fprintf(stderr, "dlsym interface failed\n");
        return 4;
    }
    get_dpms_types[0] = &dpms_interface;
    get_dpms_types[1] = wl_output_iface;

    void *display = p_wl_display_connect(NULL);
    if (!display) {
        fprintf(stderr, "cannot connect to the wayland display\n");
        return 5;
    }
    void *registry = display_get_registry(display);
    static const struct wl_registry_listener listener = { on_global, on_global_remove };
    p_wl_proxy_add_listener(registry, (void (**)(void))&listener, NULL);
    p_wl_display_roundtrip(display);
    if (getenv("SHENG_DPMS_DEBUG"))
        fprintf(stderr, "mgr=%u outputs=%d\n", mgr_name, n_outputs);

    if (!mgr_name || n_outputs == 0) {
        fprintf(stderr, "no dpms manager or no outputs (%u/%d)\n", mgr_name, n_outputs);
        return 6;
    }
    void *mgr = registry_bind(registry, mgr_name, &mgr_interface, 1);
    if (!mgr) {
        fprintf(stderr, "cannot bind the dpms manager\n");
        return 7;
    }
    for (int i = 0; i < n_outputs; i++) {
        void *out = registry_bind(registry, out_names[i], wl_output_iface, 1);
        if (!out)
            continue;
        union wl_argument args[2];
        args[0].n = 0;
        args[1].o = out;
        void *dpms = p_wl_proxy_marshal_array_flags(mgr, 0, &dpms_interface, 1, 0, args);
        if (!dpms)
            continue;
        union wl_argument set[1];
        set[0].u = mode;
        /* the proxy was created with version 1 — marshal_flags must use the same */
        p_wl_proxy_marshal_array_flags(dpms, 0, NULL, 1, 0, set);
    }
    if (p_wl_display_flush(display) < 0)
        fprintf(stderr, "flush failed\n");
    /* No roundtrip: the requests are already in the socket, and reading would
     * block on the compositor's event queue (this tool must return in ~ms). */
    usleep(10000);
    p_wl_display_disconnect(display);
    return 0;
}
