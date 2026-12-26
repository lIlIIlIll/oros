/*
 * Narrow ALPN peer for one specific TLS behaviour: a server that has a protocol
 * list but none in common with the client. RFC 7301 §3.2 makes that fatal, so
 * this fixture returns SSL_TLSEXT_ERR_ALERT_FATAL from the selection callback
 * and OpenSSL emits the real `no_application_protocol` alert. A client must not
 * read a fallback protocol out of that flight.
 *
 *   alpn_fatal_peer <cert.pem> <key.pem> <server-protocol> <12|13>
 *
 * Prints the port, observes the actual fatal alert, then holds the listener
 * until the harness confirms the client exited. A queued second dial fails.
 *
 * Deliberately small: no protocol driving, no HTTP, no fallback. It exists only
 * so the ALPN refusal is observed as a real TLS alert rather than inferred.
 */
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <poll.h>
#include <unistd.h>

static const char *g_server_protocol;

static int select_cb(SSL *ssl, const unsigned char **out, unsigned char *outlen,
    const unsigned char *in, unsigned int inlen, void *arg) {
    (void)ssl;
    (void)arg;
    unsigned int index = 0;
    while (index < inlen) {
        unsigned int length = in[index];
        if (length == 0 || index + 1u + length > inlen) {
            return SSL_TLSEXT_ERR_ALERT_FATAL;
        }
        if (length == strlen(g_server_protocol) &&
            memcmp(in + index + 1u, g_server_protocol, length) == 0) {
            *out = in + index + 1u;
            *outlen = (unsigned char)length;
            return SSL_TLSEXT_ERR_OK;
        }
        index += 1u + length;
    }
    /* No overlap: the only conforming answer is a fatal alert. */
    return SSL_TLSEXT_ERR_ALERT_FATAL;
}

static void record_alert(int writing, int version, int type, const void *bytes,
    size_t length, SSL *ssl, void *arg) {
    (void)version;
    (void)ssl;
    const unsigned char *message = bytes;
    if (writing && type == SSL3_RT_ALERT && length == 2 &&
        message[0] == SSL3_AL_FATAL && message[1] == SSL_AD_NO_APPLICATION_PROTOCOL) {
        *(int *)arg = 1;
    }
}

int main(int argc, char **argv) {
    if (argc != 5 || (strcmp(argv[4], "12") != 0 && strcmp(argv[4], "13") != 0)) {
        fprintf(stderr, "usage: %s <cert.pem> <key.pem> <server-protocol> <12|13>\n", argv[0]);
        return 2;
    }
    g_server_protocol = argv[3];
    int version = strcmp(argv[4], "12") == 0 ? TLS1_2_VERSION : TLS1_3_VERSION;

    SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
    if (ctx == NULL) { return 2; }
    if (SSL_CTX_set_min_proto_version(ctx, version) != 1 || SSL_CTX_set_max_proto_version(ctx, version) != 1) {
        return 2;
    }
    if (SSL_CTX_use_certificate_chain_file(ctx, argv[1]) != 1) { return 2; }
    if (SSL_CTX_use_PrivateKey_file(ctx, argv[2], SSL_FILETYPE_PEM) != 1) { return 2; }
    SSL_CTX_set_alpn_select_cb(ctx, select_cb, NULL);
    int alerted = 0;
    SSL_CTX_set_msg_callback(ctx, record_alert);
    SSL_CTX_set_msg_callback_arg(ctx, &alerted);

    int listener = socket(AF_INET, SOCK_STREAM, 0);
    if (listener < 0) { return 2; }
    int reuse = 1;
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(listener, (struct sockaddr *)&address, sizeof(address)) != 0) { return 2; }
    if (listen(listener, 1) != 0) { return 2; }
    socklen_t size = sizeof(address);
    if (getsockname(listener, (struct sockaddr *)&address, &size) != 0) { return 2; }
    printf("%d\n", (int)ntohs(address.sin_port));
    fflush(stdout);

    int peer = accept(listener, NULL, NULL);
    if (peer < 0) { return 2; }
    SSL *ssl = SSL_new(ctx);
    SSL_set_fd(ssl, peer);
    int status = SSL_accept(ssl);
    int matched = status != 1 && alerted && SSL_version(ssl) == version;
    const char *result = matched ? "fatal-alert-sent" : "wrong-handshake-result";
    printf("RESULT %s\n", result);
    fflush(stdout);
    SSL_free(ssl);
    close(peer);
    struct pollfd queued = { .fd = listener, .events = POLLIN };
    int no_redial = getchar() == '\n' && poll(&queued, 1, 0) == 0;
    close(listener);
    SSL_CTX_free(ctx);
    return matched && no_redial ? 0 : 3;
}
