/*
 * libFuzzer harness for i3's command language parser (src/commands_parser.c),
 * the grammar behind IPC RUN_COMMAND messages and binding commands. Built like
 * upstream's test.commands_parser (-DTEST_PARSER): the generated parser tables
 * and parser_util.c are real, the cmd_* handlers are upstream's printing stubs.
 * No state is kept between inputs.
 */
#include "all.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    char *input = malloc(size + 1);
    if (input == NULL) {
        return 0;
    }
    memcpy(input, data, size);
    input[size] = '\0';

    yajl_gen gen = yajl_gen_alloc(NULL);
    CommandResult *result = parse_command(input, gen, NULL);
    command_result_free(result);
    yajl_gen_free(gen);
    free(input);
    return 0;
}
