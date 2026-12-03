/*
 * sheng-osk-gate.so — swallow fcitx5's automatic on-screen-keyboard pop, and
 * expose a simple "a text field is focused" flag.
 *
 *   showVirtualKeyboard (a text field gained focus) -> text-active=1, DO NOT pop
 *   hideVirtualKeyboard (lost focus)                 -> text-active=0, forward
 *
 * The daemon (sheng-osk-tap.py) opens the keyboard on a DOUBLE-TAP when that
 * flag is 1 and the keyboard isn't already up.
 *
 * Verified: libFcitx5Core.so.5.1.19 exports both; called via @plt.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static const char *rt_dir(void) {
    const char *rt = getenv("XDG_RUNTIME_DIR");
    return (rt && rt[0]) ? rt : "/tmp";
}

static void append_log(const char *msg) {
    char p[512];
    snprintf(p, sizeof p, "%s/sheng-osk-req.log", rt_dir());
    int fd = open(p, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    char b[128];
    int n = snprintf(b, sizeof b, "%.3f %s\n",
                     (double)t.tv_sec + (double)t.tv_nsec / 1e9, msg);
    if (n > 0) { ssize_t r = write(fd, b, (size_t)n); (void)r; }
    close(fd);
}

static void write_str(const char *name, const char *v) {
    char p[512];
    snprintf(p, sizeof p, "%s/%s", rt_dir(), name);
    int fd = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return;
    ssize_t r = write(fd, v, strlen(v));
    (void)r;
    close(fd);
}

/* a text field gained focus: mark it, DO NOT pop */
void _ZNK5fcitx20UserInterfaceManager19showVirtualKeyboardEv(void *self) {
    (void)self;
    write_str("sheng-osk-textactive", "1\n");
    append_log("show -> text-active=1 (auto-pop suppressed)");
}

/* a text field lost focus: clear the mark, and let the real hide run */
void _ZNK5fcitx20UserInterfaceManager19hideVirtualKeyboardEv(void *self) {
    write_str("sheng-osk-textactive", "0\n");
    append_log("hide -> text-active=0");
    static void (*real)(void *) = 0;
    if (!real) {
        real = (void (*)(void *))
            dlsym(RTLD_NEXT, "_ZNK5fcitx20UserInterfaceManager19hideVirtualKeyboardEv");
    }
    if (real) real(self);
}
