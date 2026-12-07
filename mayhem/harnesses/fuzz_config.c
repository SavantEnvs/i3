/*
 * libFuzzer harness for i3's configuration file parser: the same path as
 * `i3 -C -c FILE` (src/main.c), i.e. load_configuration(path, C_VALIDATE)
 * with no X connection (conn == NULL). Reaches src/config_parser.c
 * (parse_file, variable expansion, include), src/config_directives.c,
 * src/bindings.c and src/match.c.
 *
 * The input is written to a scratch file under $TMPDIR and loaded from there.
 * `include` runs wordexp(3) without WRDE_NOCMD; the harness is linked with
 * -Wl,--wrap=wordexp and wordexp_nocmd.c, which adds WRDE_NOCMD, so command
 * substitution in a fuzzed config fails instead of running a shell.
 *
 * Kept state: load_configuration() itself re-initializes `config`, `modes`,
 * the included-file list and the variables on every call; the remaining
 * lists it only appends to (assignments, ws_assignments, barconfigs) and the
 * previous modes/bindings are freed by reset_config() below after each input,
 * so each input starts from the same empty configuration.
 */
#include "all.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void reset_config(void) {
    while (!SLIST_EMPTY(&modes)) {
        struct Mode *mode = SLIST_FIRST(&modes);
        while (!TAILQ_EMPTY(mode->bindings)) {
            Binding *bind = TAILQ_FIRST(mode->bindings);
            TAILQ_REMOVE(mode->bindings, bind, bindings);
            binding_free(bind);
        }
        FREE(mode->bindings);
        FREE(mode->name);
        SLIST_REMOVE(&modes, mode, Mode, modes);
        FREE(mode);
    }
    while (!TAILQ_EMPTY(&assignments)) {
        Assignment *assign = TAILQ_FIRST(&assignments);
        if (assign->type == A_TO_WORKSPACE || assign->type == A_TO_WORKSPACE_NUMBER) {
            FREE(assign->dest.workspace);
        } else if (assign->type == A_COMMAND) {
            FREE(assign->dest.command);
        } else if (assign->type == A_TO_OUTPUT) {
            FREE(assign->dest.output);
        }
        match_free(&(assign->match));
        TAILQ_REMOVE(&assignments, assign, assignments);
        FREE(assign);
    }
    while (!TAILQ_EMPTY(&ws_assignments)) {
        struct Workspace_Assignment *assign = TAILQ_FIRST(&ws_assignments);
        FREE(assign->name);
        FREE(assign->output);
        TAILQ_REMOVE(&ws_assignments, assign, ws_assignments);
        FREE(assign);
    }
    while (!TAILQ_EMPTY(&barconfigs)) {
        Barconfig *barconfig = TAILQ_FIRST(&barconfigs);
        FREE(barconfig->id);
        for (int c = 0; c < barconfig->num_outputs; c++) {
            free(barconfig->outputs[c]);
        }
        while (!TAILQ_EMPTY(&(barconfig->bar_bindings))) {
            struct Barbinding *binding = TAILQ_FIRST(&(barconfig->bar_bindings));
            FREE(binding->command);
            TAILQ_REMOVE(&(barconfig->bar_bindings), binding, bindings);
            FREE(binding);
        }
        while (!TAILQ_EMPTY(&(barconfig->tray_outputs))) {
            struct tray_output_t *tray_output = TAILQ_FIRST(&(barconfig->tray_outputs));
            FREE(tray_output->output);
            TAILQ_REMOVE(&(barconfig->tray_outputs), tray_output, tray_outputs);
            FREE(tray_output);
        }
        FREE(barconfig->outputs);
        FREE(barconfig->socket_path);
        FREE(barconfig->status_command);
        FREE(barconfig->workspace_command);
        FREE(barconfig->i3bar_command);
        FREE(barconfig->font);
        TAILQ_REMOVE(&barconfigs, barconfig, configs);
        FREE(barconfig);
    }
    FREE(config.ipc_socket_path);
    FREE(config.restart_state_path);
    FREE(config.fake_outputs);
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    const char *tmpdir = getenv("TMPDIR");
    if (tmpdir == NULL || *tmpdir == '\0') {
        tmpdir = "/tmp";
    }
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/i3-fuzz-config-XXXXXX", tmpdir);
    int fd = mkstemp(path);
    if (fd == -1) {
        abort();
    }
    size_t off = 0;
    while (off < size) {
        ssize_t n = write(fd, data + off, size - off);
        if (n <= 0) {
            abort();
        }
        off += (size_t)n;
    }
    close(fd);

    load_configuration(path, C_VALIDATE);

    unlink(path);
    reset_config();
    return 0;
}
