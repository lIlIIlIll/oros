#include "ol_zlib.h"
#include <stddef.h>
#include <stdlib.h>
#include <zlib.h>

_Static_assert(sizeof(ol_zlib_step_result) == 16 && offsetof(ol_zlib_step_result, consumed) == 8 &&
               offsetof(ol_zlib_step_result, produced) == 12, "Unexpected zlib adapter ABI");

typedef struct {
    z_stream stream;
    int encode;
} ol_zlib_session;

int32_t ol_zlib_begin(ol_zlib_step_result *result, int32_t window_bits, int32_t encode)
{
    ol_zlib_session *session = calloc(1, sizeof(*session));
    if (!session) {
        return Z_MEM_ERROR;
    }
    session->encode = encode;
    int status = encode ? deflateInit2(&session->stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED,
                                      window_bits, 8, Z_DEFAULT_STRATEGY)
                        : inflateInit2(&session->stream, window_bits);
    if (status != Z_OK) {
        free(session);
        return status;
    }
    *result = (ol_zlib_step_result){ .handle = session };
    return Z_OK;
}

int32_t ol_zlib_step(ol_zlib_step_result *result, const uint8_t *input, uint32_t size,
                     uint8_t *output, uint32_t capacity, int32_t finish)
{
    ol_zlib_session *session = result->handle;
    z_stream *stream = &session->stream;
    /* The managed caller pins two distinct buffers for exactly this step. zlib
       consumes but never modifies input. Clear both borrows before returning. */
    stream->next_in = (Bytef *)input;
    stream->avail_in = size;
    stream->next_out = output;
    stream->avail_out = capacity;
    int status = session->encode ? deflate(stream, finish ? Z_FINISH : Z_NO_FLUSH)
                                 : inflate(stream, Z_NO_FLUSH);
    result->consumed = size - stream->avail_in;
    result->produced = capacity - stream->avail_out;
    stream->next_in = Z_NULL;
    stream->next_out = Z_NULL;
    return status;
}

int32_t ol_zlib_end(ol_zlib_step_result *result)
{
    ol_zlib_session *session = result->handle;
    int status = session->encode ? deflateEnd(&session->stream) : inflateEnd(&session->stream);
    free(session);
    result->handle = NULL;
    return status;
}
