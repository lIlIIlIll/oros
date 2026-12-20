#define PCRE2_CODE_UNIT_WIDTH 8
#include <pcre2.h>
#include "ol_pcre2.h"
#include <stddef.h>
#include <stdlib.h>

_Static_assert(sizeof(ol_rx_build) == 32 && offsetof(ol_rx_build, offset) == 8 &&
               offsetof(ol_rx_build, match_limit) == 16 && offsetof(ol_rx_build, depth_limit) == 20 &&
               offsetof(ol_rx_build, heap_kib) == 24 && offsetof(ol_rx_build, groups) == 28,
               "Unsupported PCRE2 adapter layout");

#define OL_RX_MAX_CODE_BYTES (1024 * 1024)
#define OL_RX_MAX_NESTING 128

typedef struct {
    pcre2_code *code;
    pcre2_match_context *context;
    uint32_t groups;
} ol_rx_program;

void ol_rx_free(void *handle)
{
    ol_rx_program *program = handle;
    pcre2_match_context_free(program->context);
    pcre2_code_free(program->code);
    free(program);
}

static int compile_pattern(ol_rx_program *program, const uint8_t *data, size_t size, ol_rx_build *build)
{
    pcre2_compile_context *context = pcre2_compile_context_create(NULL);
    if (!context) {
        return PCRE2_ERROR_NOMEMORY;
    }
    pcre2_set_parens_nest_limit(context, OL_RX_MAX_NESTING);
    pcre2_set_max_pattern_compiled_length(context, OL_RX_MAX_CODE_BYTES);
    PCRE2_SIZE offset = 0;
    int status = 0;
    uint32_t flags = PCRE2_UTF | PCRE2_UCP | PCRE2_NEVER_BACKSLASH_C;
    program->code = pcre2_compile(size ? data : (PCRE2_SPTR)"", size, flags, &status, &offset, context);
    pcre2_compile_context_free(context);
    if (!program->code) {
        if (offset <= size) {
            build->offset = (int64_t)offset;
        }
        return status == PCRE2_ERROR_HEAP_FAILED ? PCRE2_ERROR_NOMEMORY : status;
    }
    status = pcre2_pattern_info(program->code, PCRE2_INFO_CAPTURECOUNT, &program->groups);
    if (status != 0) {
        return status;
    }
    return program->groups > build->groups ? PCRE2_ERROR_TOO_MANY_CAPTURES : 0;
}

int32_t ol_rx_compile(const uint8_t *pattern, int64_t size, ol_rx_build *build)
{
    ol_rx_program *program = calloc(1, sizeof(*program));
    if (!program) {
        return PCRE2_ERROR_NOMEMORY;
    }
    int status = compile_pattern(program, pattern, (size_t)size, build);
    if (status != 0) {
        ol_rx_free(program);
        return status;
    }
    program->context = pcre2_match_context_create(NULL);
    if (!program->context) {
        ol_rx_free(program);
        return PCRE2_ERROR_NOMEMORY;
    }
    pcre2_set_match_limit(program->context, build->match_limit);
    pcre2_set_depth_limit(program->context, build->depth_limit);
    pcre2_set_heap_limit(program->context, build->heap_kib);
    build->groups = program->groups;
    build->program = program;
    return 0;
}

int32_t ol_rx_match(void *handle, const uint8_t *subject, int64_t size, int32_t whole,
                    int64_t *pairs, int64_t capacity)
{
    const ol_rx_program *program = handle;
    int64_t needed = 2 * ((int64_t)program->groups + 1);
    if (capacity != needed) {
        return PCRE2_ERROR_BADOPTION;
    }
    pcre2_match_data *data = pcre2_match_data_create_from_pattern(program->code, NULL);
    if (!data) {
        return PCRE2_ERROR_NOMEMORY;
    }
    uint32_t options = whole ? PCRE2_ANCHORED | PCRE2_ENDANCHORED : 0;
    int status = pcre2_match(program->code, size ? subject : (PCRE2_SPTR)"", (size_t)size, 0, options,
                             data, program->context);
    if (status > 0) {
        PCRE2_SIZE *offsets = pcre2_get_ovector_pointer(data);
        /* Anchoring constrains consumption, not the reported start. PCRE2's
           \\K may reset group zero after consuming a prefix; do not turn a
           successful anchored match into a miss after alternatives are resolved. */
        for (int64_t i = 0; i < needed; ++i) {
            pairs[i] = offsets[i] == PCRE2_UNSET ? -1 : (int64_t)offsets[i];
        }
    }
    /* Match data references the subject and must die before the caller unpins it. */
    pcre2_match_data_free(data);
    return status;
}

int32_t ol_rx_is_limit(int32_t status)
{
    switch (status) {
        case PCRE2_ERROR_PARENTHESES_NEST_TOO_DEEP:
        case PCRE2_ERROR_PATTERN_TOO_LARGE:
        case PCRE2_ERROR_PATTERN_COMPILED_SIZE_TOO_BIG:
        case PCRE2_ERROR_PATTERN_STRING_TOO_LONG:
        case PCRE2_ERROR_TOO_MANY_CAPTURES:
        case PCRE2_ERROR_MATCHLIMIT:
        case PCRE2_ERROR_DEPTHLIMIT:
        case PCRE2_ERROR_HEAPLIMIT:
            return 1;
        default:
            return 0;
    }
}
