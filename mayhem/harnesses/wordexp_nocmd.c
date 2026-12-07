/*
 * Linked with -Wl,--wrap=wordexp into the i3-config and i3-layout harnesses.
 *
 * The config `include` directive expands its argument with wordexp(3) without
 * WRDE_NOCMD (src/config_directives.c), so a fuzzed config could run shell
 * command substitutions ($(...) or `...`). This libc wrapper adds WRDE_NOCMD:
 * wordexp() then returns WRDE_CMDSUB for such a pattern instead of running a
 * shell, which i3 already handles as a failed expansion (it logs the error and
 * skips the include). Everything else wordexp() does (tilde, variables,
 * globbing) is unchanged.
 */
#include <wordexp.h>

int __real_wordexp(const char *words, wordexp_t *pwordexp, int flags);

int __wrap_wordexp(const char *words, wordexp_t *pwordexp, int flags) {
    return __real_wordexp(words, pwordexp, flags | WRDE_NOCMD);
}
