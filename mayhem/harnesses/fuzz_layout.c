/*
 * libFuzzer harness for i3's layout JSON loader (src/load_layout.c): the
 * `append_layout <file>` command (src/commands.c cmd_append_layout) and the
 * in-place restart state (`i3 -L`). Per input it does what cmd_append_layout
 * does with the file contents: json_validate(), json_determine_content(), then
 * tree_append_json() into the focused workspace (or the output's content
 * container for workspace layouts). Container creation reaches src/con.c,
 * src/floating.c, src/match.c (swallow criteria), marks and src/tree.c.
 *
 * The layout is appended TWICE, as two `append_layout` commands with the same
 * file would, so bugs that need state left behind by one append (e.g. a
 * container orphaned by a failed parse) reproduce from a single input.
 *
 * Environment: i3 is set up as src/main.c does (default config, tree_init,
 * one fake output via fake_outputs_init) but with an X connection in error
 * state: xcb_connect() to a display that does not exist returns a connection
 * object on which every request is a no-op and every reply is NULL, which is
 * how i3 code already behaves when X requests fail. The fake screen and
 * visual only provide the fields i3 reads during container creation.
 *
 * Kept state, reset per input. The teardown never walks the tree the input
 * left behind (it may hold dangling pointers after an upstream bug) and never
 * runs i3's close logic:
 *  - after setup, the harness snapshots every container in `all_cons` (the
 *    baseline tree: root, output, content, workspace, dock areas, ...) with
 *    its parent and the order of its nodes/focus/floating children;
 *  - after each input, every container in `all_cons` that is not in the
 *    baseline was created by the input and is still allocated (i3 unlinks a
 *    container from `all_cons` in con_free()), so it is released with
 *    x_con_kill() + con_free(), the release tree_close_internal() ends with;
 *    this includes containers orphaned by a failed parse;
 *  - the baseline containers' parent pointers, child lists, `all_cons`, the
 *    workspace's layout fields and `focused` are then rebuilt from the
 *    snapshot;
 *  - load_layout.c's file-static `last_key` is never reset upstream, so every
 *    input is preceded by parsing a fixed one-key document ("type").
 */
#include "all.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern xcb_visualtype_t *visual_type; /* src/main.c */

static xcb_screen_t fake_screen;
static xcb_visualtype_t fake_visual = {
    .visual_id = 1,
    ._class = XCB_VISUAL_CLASS_TRUE_COLOR,
    .bits_per_rgb_value = 8,
    .red_mask = 0xff0000,
    .green_mask = 0xff00,
    .blue_mask = 0xff,
};
static Con *workspace;
static layout_t ws_layout, ws_last_split_layout, ws_workspace_layout;
static void take_snapshot(void);

int LLVMFuzzerInitialize(int *argc, char ***argv) {
    /* Default configuration (empty config file), as i3 loads before the tree. */
    const char *tmpdir = getenv("TMPDIR");
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/i3-fuzz-layout-config-XXXXXX",
             (tmpdir != NULL && *tmpdir != '\0') ? tmpdir : "/tmp");
    int fd = mkstemp(path);
    if (fd == -1) {
        abort();
    }
    close(fd);
    load_configuration(path, C_VALIDATE);
    unlink(path);

    conn = xcb_connect("i3-fuzz.invalid:0", NULL);
    root_screen = &fake_screen;
    root = 1;
    root_depth = 24;
    visual_type = &fake_visual;

    xcb_get_geometry_reply_t geometry = {.width = 1280, .height = 800};
    tree_init(&geometry);
    fake_outputs_init("1280x800+0+0");
    workspace = con_get_workspace(focused);
    if (workspace == NULL) {
        abort();
    }
    ws_layout = workspace->layout;
    ws_last_split_layout = workspace->last_split_layout;
    ws_workspace_layout = workspace->workspace_layout;
    if (focused != workspace) {
        abort();
    }
    take_snapshot();
    return 0;
}

struct snapshot {
    Con *con;
    Con *parent;
    Con **nodes, **focus, **floating;
    size_t n_nodes, n_focus, n_floating;
};
static struct snapshot *baseline;
static size_t n_baseline;

#define SNAP_LIST(head, field, out, n)              \
    do {                                            \
        Con *c_;                                    \
        (n) = 0;                                    \
        TAILQ_FOREACH (c_, (head), field) {         \
            (n)++;                                  \
        }                                           \
        (out) = smalloc(((n) + 1) * sizeof(Con *)); \
        size_t i_ = 0;                              \
        TAILQ_FOREACH (c_, (head), field) {         \
            (out)[i_++] = c_;                       \
        }                                           \
    } while (0)

#define RESTORE_LIST(head, field, in, n)                \
    do {                                                \
        TAILQ_INIT(head);                               \
        for (size_t i_ = 0; i_ < (n); i_++) {           \
            TAILQ_INSERT_TAIL((head), (in)[i_], field); \
        }                                               \
    } while (0)

static void take_snapshot(void) {
    Con *con;
    TAILQ_FOREACH (con, &all_cons, all_cons) {
        n_baseline++;
    }
    baseline = scalloc(n_baseline, sizeof(*baseline));
    size_t i = 0;
    TAILQ_FOREACH (con, &all_cons, all_cons) {
        struct snapshot *s = &baseline[i++];
        s->con = con;
        s->parent = con->parent;
        SNAP_LIST(&(con->nodes_head), nodes, s->nodes, s->n_nodes);
        SNAP_LIST(&(con->focus_head), focused, s->focus, s->n_focus);
        SNAP_LIST(&(con->floating_head), floating_windows, s->floating, s->n_floating);
    }
}

static bool in_baseline(const Con *con) {
    for (size_t i = 0; i < n_baseline; i++) {
        if (baseline[i].con == con) {
            return true;
        }
    }
    return false;
}

static void reset_tree(void) {
    Con *con, *next;
    size_t live = 0;
    TAILQ_FOREACH (con, &all_cons, all_cons) {
        live += in_baseline(con);
    }
    if (live != n_baseline) {
        fprintf(stderr, "HARNESSCHECK baseline con freed\n");
        abort();
    }
    for (con = TAILQ_FIRST(&all_cons); con != NULL; con = next) {
        next = TAILQ_NEXT(con, all_cons);
        if (!in_baseline(con)) {
            /* Only containers that got as far as x_con_init() have an X
             * state (and a frame id) to release; a container still being
             * parsed was only created with con_new_skeleton(). */
            if (con->frame.id != XCB_NONE) {
                x_con_kill(con);
            }
            con_free(con);
        }
    }
    TAILQ_INIT(&all_cons);
    for (size_t i = 0; i < n_baseline; i++) {
        struct snapshot *s = &baseline[i];
        TAILQ_INSERT_TAIL(&all_cons, s->con, all_cons);
        s->con->parent = s->parent;
        RESTORE_LIST(&(s->con->nodes_head), nodes, s->nodes, s->n_nodes);
        RESTORE_LIST(&(s->con->focus_head), focused, s->focus, s->n_focus);
        RESTORE_LIST(&(s->con->floating_head), floating_windows, s->floating, s->n_floating);
    }
    workspace->layout = ws_layout;
    workspace->last_split_layout = ws_last_split_layout;
    workspace->workspace_layout = ws_workspace_layout;
    focused = workspace;
}

static void append_layout(const char *buf, size_t size) {
    /* As cmd_append_layout(): reject invalid JSON and unknown contents. */
    if (!json_validate(buf, size)) {
        return;
    }
    const json_content_t content = json_determine_content(buf, size);
    if (content == JSON_CONTENT_UNKNOWN) {
        return;
    }
    Con *parent = (content == JSON_CONTENT_WORKSPACE) ? workspace->parent : workspace;
    char *errormsg = NULL;
    tree_append_json(parent, buf, size, &errormsg);
    free(errormsg);
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    static const char reset_doc[] = "{\"type\": \"con\"}";
    (void)json_determine_content(reset_doc, sizeof(reset_doc) - 1);

    /* cmd_append_layout reads the file with slurp(): a buffer and a length. */
    char *buf = smalloc(size + 1);
    memcpy(buf, data, size);
    buf[size] = '\0';

    append_layout(buf, size);
    append_layout(buf, size);

    free(buf);
    reset_tree();
    return 0;
}
