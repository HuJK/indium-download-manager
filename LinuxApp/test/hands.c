// A mouse and a keyboard for a Wayland desktop without them (wlr-virtual-pointer, virtual-keyboard). They stay: with a keyboard that comes
// anew for each word, the first letters are lost. Reads "move X Y", "down BUTTON", "up BUTTON", "scroll LINES", "key ctrl+Return" and "type TEXT".
//   hands WIDTH HEIGHT < commands
#define _GNU_SOURCE
#include <linux/input-event-codes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include <xkbcommon/xkbcommon.h>

static const struct wl_message pointer_requests[] = {
    {"motion", "uff", (const struct wl_interface *[3]) {0}}, {"motion_absolute", "uuuuu", (const struct wl_interface *[5]) {0}},
    {"button", "uuu", (const struct wl_interface *[3]) {0}}, {"axis", "uuf", (const struct wl_interface *[3]) {0}}, {"frame", "", NULL},
};
static const struct wl_interface pointer_interface = {"zwlr_virtual_pointer_v1", 1, 5, pointer_requests, 0, NULL};
static const struct wl_interface *create_types[] = {&wl_seat_interface, &pointer_interface};
static const struct wl_message manager_requests[] = {{"create_virtual_pointer", "?on", create_types}};
static const struct wl_interface manager_interface = {"zwlr_virtual_pointer_manager_v1", 1, 1, manager_requests, 0, NULL};

static const struct wl_message keyboard_requests[] = {
    {"keymap", "uhu", (const struct wl_interface *[3]) {0}}, {"key", "uuu", (const struct wl_interface *[3]) {0}}, {"modifiers", "uuuu", (const struct wl_interface *[4]) {0}},
};
static const struct wl_interface keyboard_interface = {"zwp_virtual_keyboard_v1", 1, 3, keyboard_requests, 0, NULL};
static const struct wl_interface *keyboard_types[] = {&wl_seat_interface, &keyboard_interface};
static const struct wl_message keyboards_requests[] = {{"create_virtual_keyboard", "on", keyboard_types}};
static const struct wl_interface keyboards_interface = {"zwp_virtual_keyboard_manager_v1", 1, 1, keyboards_requests, 0, NULL};

static struct wl_proxy *manager, *keyboards, *keyboard;
static struct wl_seat *seat;
static struct xkb_keymap *keymap;

static void global(void *data, struct wl_registry *registry, uint32_t name, const char *interface, uint32_t version) {
    (void) data, (void) version;
    if (strcmp(interface, manager_interface.name) == 0)
        manager = wl_registry_bind(registry, name, &manager_interface, 1);
    else if (strcmp(interface, keyboards_interface.name) == 0)
        keyboards = wl_registry_bind(registry, name, &keyboards_interface, 1);
    else if (strcmp(interface, wl_seat_interface.name) == 0)
        seat = wl_registry_bind(registry, name, &wl_seat_interface, 1);
}
static void gone(void *data, struct wl_registry *registry, uint32_t name) { (void) data, (void) registry, (void) name; }

static uint32_t now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint32_t) (t.tv_sec * 1000 + t.tv_nsec / 1000000);
}

static void nap(int milliseconds) { usleep((useconds_t) milliseconds * 1000); }

/// Presses the key that has this symbol, with what must be held for it.
static void press(xkb_keysym_t symbol, uint32_t held) {
    for (xkb_keycode_t key = xkb_keymap_min_keycode(keymap); key <= xkb_keymap_max_keycode(keymap); key++)
        for (xkb_level_index_t level = 0; level < 2; level++) {
            const xkb_keysym_t *symbols;
            if (xkb_keymap_key_get_syms_by_level(keymap, key, 0, level, &symbols) != 1 || symbols[0] != symbol)
                continue;
            uint32_t all = held | (level == 1 ? 1u << xkb_keymap_mod_get_index(keymap, XKB_MOD_NAME_SHIFT) : 0);
            wl_proxy_marshal(keyboard, 2, all, 0u, 0u, 0u);
            wl_proxy_marshal(keyboard, 1, now(), key - 8, 1u);
            wl_proxy_marshal(keyboard, 1, now(), key - 8, 0u);
            wl_proxy_marshal(keyboard, 2, 0u, 0u, 0u, 0u);
            return;
        }
    fprintf(stderr, "no key for %#x\n", symbol);
}

static void press_named(char *name) {
    uint32_t held = 0, keys[3], count = 0;
    for (char *plus; (plus = strchr(name, '+')) != NULL && plus[1] != 0 && count < 3; name = plus + 1) {
        *plus = 0;
        int is_ctrl = strcmp(name, "ctrl") == 0, is_alt = strcmp(name, "alt") == 0;
        held |= 1u << xkb_keymap_mod_get_index(keymap, is_ctrl ? XKB_MOD_NAME_CTRL : is_alt ? XKB_MOD_NAME_ALT : XKB_MOD_NAME_SHIFT);
        // As a real keyboard has it: the window library knows what is held from these keys.
        keys[count] = is_ctrl ? KEY_LEFTCTRL : is_alt ? KEY_LEFTALT : KEY_LEFTSHIFT;
        wl_proxy_marshal(keyboard, 1, now(), keys[count++], 1u);
    }
    press(xkb_keysym_from_name(name, XKB_KEYSYM_NO_FLAGS), held);
    while (count > 0)
        wl_proxy_marshal(keyboard, 1, now(), keys[--count], 0u);
}

int main(int count, char **words) {
    struct wl_display *display = wl_display_connect(NULL);
    if (count != 3 || display == NULL)
        return 1;
    uint32_t width = (uint32_t) atoi(words[1]), height = (uint32_t) atoi(words[2]);
    struct wl_registry *registry = wl_display_get_registry(display);
    wl_registry_add_listener(registry, &(struct wl_registry_listener) {global, gone}, NULL);
    wl_display_roundtrip(display);
    if (manager == NULL || keyboards == NULL || seat == NULL)
        return 2;
    keyboard = wl_proxy_marshal_flags(keyboards, 0, &keyboard_interface, 1, 0, seat, NULL);
    keymap = xkb_keymap_new_from_names(xkb_context_new(XKB_CONTEXT_NO_FLAGS), &(struct xkb_rule_names) {.layout = "us"}, XKB_KEYMAP_COMPILE_NO_FLAGS);
    char *text = xkb_keymap_get_as_string(keymap, XKB_KEYMAP_FORMAT_TEXT_V1);
    int file = memfd_create("keymap", 0);
    if (write(file, text, strlen(text) + 1) < 0)
        return 3;
    wl_proxy_marshal(keyboard, 0, 1u, file, (uint32_t) strlen(text) + 1);
    struct wl_proxy *pointer = wl_proxy_marshal_flags(manager, 0, &pointer_interface, 1, 0, NULL, NULL);
    wl_display_roundtrip(display);
    char line[2000];
    while (fgets(line, sizeof line, stdin) != NULL) {
        line[strcspn(line, "\n")] = 0;
        if (strncmp(line, "key ", 4) == 0 || strncmp(line, "type ", 5) == 0) {
            if (line[0] == 'k')
                press_named(line + 4);
            else
                for (const char *c = line + 5; *c != 0; c++) {
                    press(xkb_utf32_to_keysym((uint32_t) *c), 0);
                    wl_display_roundtrip(display);
                    nap(8);
                }
            wl_display_roundtrip(display);
            continue;
        }
        char what[20] = "";
        int a = 0, b = 0;
        sscanf(line, "%19s %d %d", what, &a, &b);
        uint32_t button = a == 3 ? BTN_RIGHT : a == 2 ? BTN_MIDDLE : BTN_LEFT;
        if (strcmp(what, "move") == 0)
            wl_proxy_marshal(pointer, 1, now(), (uint32_t) a, (uint32_t) b, width, height);
        else if (strcmp(what, "down") == 0 || strcmp(what, "up") == 0)
            wl_proxy_marshal(pointer, 2, now(), button, (uint32_t) (what[0] == 'd'));
        else if (strcmp(what, "scroll") == 0)
            wl_proxy_marshal(pointer, 3, now(), 0u, wl_fixed_from_int(15 * a));
        else
            continue;
        wl_proxy_marshal(pointer, 4);
        wl_display_roundtrip(display);
    }
    return 0;
}
