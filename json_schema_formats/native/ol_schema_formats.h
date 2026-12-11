#ifndef OL_SCHEMA_FORMATS_H
#define OL_SCHEMA_FORMATS_H

#include <stdint.h>

int32_t ol_schema_idna_validate(const uint8_t *input, int64_t length, int32_t ascii_only);

#endif
