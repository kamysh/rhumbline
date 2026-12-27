#include <openssl/err.h>
#include <openssl/ssl.h>

// The server has no interactive terminal for encrypted PEM passphrases.
static int no_password(char *buf, int size, int writing, void *arg) {
    return 0;
}

SSL_CTX *rh_tls_context(const char *chain, const char *key) {
    SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
    if (!ctx) return NULL;
    SSL_CTX_set_default_passwd_cb(ctx, no_password);
    SSL_CTX_set_options(ctx, SSL_OP_NO_RENEGOTIATION);
    if (!SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION) ||
        SSL_CTX_use_certificate_chain_file(ctx, chain) != 1 ||
        SSL_CTX_use_PrivateKey_file(ctx, key, SSL_FILETYPE_PEM) != 1 ||
        SSL_CTX_check_private_key(ctx) != 1) {
        SSL_CTX_free(ctx);
        return NULL;
    }
    return ctx;
}

// Pony owns the nonblocking socket. OpenSSL only sees in-memory buffers.
SSL *rh_tls_new(SSL_CTX *ctx) {
    SSL *ssl = SSL_new(ctx);
    BIO *in = BIO_new(BIO_s_mem());
    BIO *out = BIO_new(BIO_s_mem());
    if (!ssl || !in || !out) {
        SSL_free(ssl);
        BIO_free(in);
        BIO_free(out);
        return NULL;
    }
    SSL_set_bio(ssl, in, out);
    SSL_set_accept_state(ssl);
    return ssl;
}

int rh_tls_feed(SSL *ssl, const void *data, int len) {
    return BIO_write(SSL_get_rbio(ssl), data, len);
}

// SSL_read also drives the server handshake. A memory BIO never blocks on
// writes. WANT_READ means we need another TCP fragment to make progress.
int rh_tls_read(SSL *ssl, void *data, int len) {
    ERR_clear_error();
    int n = SSL_read(ssl, data, len);
    if (n > 0) return n;
    switch (SSL_get_error(ssl, n)) {
    case SSL_ERROR_WANT_READ: return 0;
    case SSL_ERROR_ZERO_RETURN: return -1;
    default: return -2;
    }
}

size_t rh_tls_pending(SSL *ssl) {
    return BIO_ctrl_pending(SSL_get_wbio(ssl));
}

int rh_tls_drain(SSL *ssl, void *data, int len) {
    return BIO_read(SSL_get_wbio(ssl), data, len);
}
