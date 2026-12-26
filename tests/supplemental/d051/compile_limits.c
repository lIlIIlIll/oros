/* Link only into the qualification consumer with --wrap. Forward every setting
   unchanged and observe the actual system engine's lower compiled-size ceiling. */
#define PCRE2_CODE_UNIT_WIDTH 8
#include <pcre2.h>
#include <stdio.h>
#include <string.h>
#include "ol_pcre2.h"

static unsigned observed;
static unsigned configured;

int __real_pcre2_set_max_pattern_compiled_length_8(pcre2_compile_context *, PCRE2_SIZE);
int __wrap_pcre2_set_max_pattern_compiled_length_8(pcre2_compile_context *ctx, PCRE2_SIZE limit)
{
    int rc = __real_pcre2_set_max_pattern_compiled_length_8(ctx, limit);
    ++observed;
    if (rc == 0 && limit == 1024 * 1024) { ++configured; }
    return rc;
}

static int compile_one(const char *pattern)
{
    ol_rx_build build = { .offset = -1, .match_limit = 100000, .depth_limit = 256, .heap_kib = 1024, .groups = 32 };
    int status = ol_rx_compile((const uint8_t *)pattern, (int64_t)strlen(pattern), &build);
    if (status == 0) { ol_rx_free(build.program); }
    return status;
}

int main(void)
{
    uint32_t link_size = 0;
    if (pcre2_config(PCRE2_CONFIG_LINKSIZE, &link_size) != 0 || link_size != 2) { return 1; }
    if (compile_one("(?:ab){100}") != 0) { return 2; }
    int status = compile_one("(?:ab){20000}");
    if (status != PCRE2_ERROR_PATTERN_TOO_LARGE || !ol_rx_is_limit(status)) { return 3; }
    if (observed != 2 || configured != 2) { return 4; }
    printf("PASS PCRE2 configured=1048576 calls=%u link-size=%u earlier-engine-limit=%d\n",
           configured, link_size, status);
    return 0;
}
