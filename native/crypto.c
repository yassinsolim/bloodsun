// OpenSSL behind a small C interface: the server's identity, the AES modes GameStream uses, and
// TLS with client certificates. Every function returns a negative number on failure.
#include <arpa/inet.h>
#include <openssl/bn.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/rand.h>
#include <openssl/rsa.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <signal.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>

#if OPENSSL_VERSION_NUMBER >= 0x40100000L
#define string_length(s) ((size_t)ASN1_STRING_get_length(s))
#else
#define string_length(s) ((size_t)ASN1_STRING_length(s))
#endif

static X509 *read_cert(const uint8_t *pem, size_t len) {
    BIO *io = BIO_new_mem_buf(pem, (int)len);
    if (!io) return NULL;
    X509 *cert = PEM_read_bio_X509(io, NULL, NULL, NULL);
    BIO_free(io);
    return cert;
}

static EVP_PKEY *read_key(const uint8_t *pem, size_t len) {
    BIO *io = BIO_new_mem_buf(pem, (int)len);
    if (!io) return NULL;
    EVP_PKEY *key = PEM_read_bio_PrivateKey(io, NULL, NULL, NULL);
    BIO_free(io);
    return key;
}

static int32_t drain(BIO *io, uint8_t *out, size_t cap) {
    char *data = NULL;
    long len = BIO_get_mem_data(io, &data);
    if (len <= 0 || (size_t)len > cap) return -1;
    memcpy(out, data, (size_t)len);
    return (int32_t)len;
}

int32_t bs_random(uint8_t *out, size_t len) {
    return RAND_bytes(out, (int)len) == 1 ? 0 : -1;
}

int32_t bs_sha256(const uint8_t *data, size_t len, uint8_t *out, size_t cap) {
    if (cap < 32) return -1;
    return EVP_Digest(data, len, out, NULL, EVP_sha256(), NULL) == 1 ? 32 : -1;
}

// A self-signed RSA-2048 certificate, valid for 20 years. Moonlight pins it when it pairs.
int32_t bs_make_identity(uint8_t *cert_out, size_t cert_cap, uint32_t *cert_len, uint8_t *key_out, size_t key_cap,
                         uint32_t *key_len) {
    int32_t result = -1;
    EVP_PKEY *key = EVP_RSA_gen(2048);
    X509 *cert = X509_new();
    BIGNUM *serial = BN_new();
    BIO *cert_io = BIO_new(BIO_s_mem());
    BIO *key_io = BIO_new(BIO_s_mem());
    if (!key || !cert || !serial || !cert_io || !key_io) goto done;

    X509_set_version(cert, 2);
    if (!BN_rand(serial, 159, BN_RAND_TOP_ANY, BN_RAND_BOTTOM_ANY)) goto done;
    BN_to_ASN1_INTEGER(serial, X509_get_serialNumber(cert));
    X509_gmtime_adj(X509_getm_notBefore(cert), 0);
    X509_gmtime_adj(X509_getm_notAfter(cert), 20L * 365 * 24 * 60 * 60);
    X509_set_pubkey(cert, key);
    X509_NAME *name = X509_NAME_new();
    if (!name) goto done;
    X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, (const uint8_t *)"Blood Sun", -1, -1, 0);
    X509_set_subject_name(cert, name);
    X509_set_issuer_name(cert, name);
    X509_NAME_free(name);
    if (!X509_sign(cert, key, EVP_sha256())) goto done;

    if (!PEM_write_bio_X509(cert_io, cert)) goto done;
    if (!PEM_write_bio_PrivateKey(key_io, key, NULL, NULL, 0, NULL, NULL)) goto done;
    int32_t c = drain(cert_io, cert_out, cert_cap);
    int32_t k = drain(key_io, key_out, key_cap);
    if (c < 0 || k < 0) goto done;
    *cert_len = (uint32_t)c;
    *key_len = (uint32_t)k;
    result = 0;
done:
    BIO_free(cert_io);
    BIO_free(key_io);
    BN_free(serial);
    X509_free(cert);
    EVP_PKEY_free(key);
    return result;
}

// The signature bytes inside a certificate, which both sides mix into the pairing hashes.
int32_t bs_cert_signature(const uint8_t *pem, size_t len, uint8_t *out, size_t cap) {
    X509 *cert = read_cert(pem, len);
    if (!cert) return -1;
    const ASN1_BIT_STRING *sig = NULL;
    X509_get0_signature(&sig, NULL, cert);
    int32_t result = -1;
    if (sig && string_length(sig) <= cap) {
        result = (int32_t)string_length(sig);
        memcpy(out, ASN1_STRING_get0_data(sig), (size_t)result);
    }
    X509_free(cert);
    return result;
}

int32_t bs_cert_fingerprint(const uint8_t *pem, size_t len, uint8_t *out, size_t cap) {
    if (cap < 32) return -1;
    X509 *cert = read_cert(pem, len);
    if (!cert) return -1;
    unsigned int size = 0;
    int ok = X509_digest(cert, EVP_sha256(), out, &size);
    X509_free(cert);
    return ok == 1 && size == 32 ? 32 : -1;
}

int32_t bs_sign(const uint8_t *key_pem, size_t key_len, const uint8_t *data, size_t len, uint8_t *out, size_t cap) {
    int32_t result = -1;
    EVP_PKEY *key = read_key(key_pem, key_len);
    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    size_t size = cap;
    if (key && ctx && EVP_DigestSignInit(ctx, NULL, EVP_sha256(), NULL, key) == 1 &&
        EVP_DigestSign(ctx, out, &size, data, len) == 1) {
        result = (int32_t)size;
    }
    EVP_MD_CTX_free(ctx);
    EVP_PKEY_free(key);
    return result;
}

int32_t bs_verify(const uint8_t *cert_pem, size_t cert_len, const uint8_t *data, size_t len, const uint8_t *sig,
                  size_t sig_len) {
    int32_t result = -1;
    X509 *cert = read_cert(cert_pem, cert_len);
    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    if (cert && ctx && EVP_DigestVerifyInit(ctx, NULL, EVP_sha256(), NULL, X509_get0_pubkey(cert)) == 1 &&
        EVP_DigestVerify(ctx, sig, sig_len, data, len) == 1) {
        result = 0;
    }
    EVP_MD_CTX_free(ctx);
    X509_free(cert);
    return result;
}

// AES-128-ECB without padding. Only pairing uses it, because the protocol says so.
int32_t bs_aes_ecb(int32_t encrypt, const uint8_t *key, size_t key_len, const uint8_t *in, size_t len, uint8_t *out,
                   size_t cap) {
    if (key_len != 16 || len % 16 != 0 || cap < len) return -1;
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    int32_t result = -1;
    int first = 0, last = 0;
    if (ctx && EVP_CipherInit_ex(ctx, EVP_aes_128_ecb(), NULL, key, NULL, encrypt) == 1 &&
        EVP_CIPHER_CTX_set_padding(ctx, 0) == 1 && EVP_CipherUpdate(ctx, out, &first, in, (int)len) == 1 &&
        EVP_CipherFinal_ex(ctx, out + first, &last) == 1) {
        result = first + last;
    }
    EVP_CIPHER_CTX_free(ctx);
    return result;
}

// AES-128-CBC with PKCS#7 padding, for audio.
int32_t bs_aes_cbc_seal(const uint8_t *key, size_t key_len, const uint8_t *iv, size_t iv_len, const uint8_t *in,
                        size_t len, uint8_t *out, size_t cap) {
    if (key_len != 16 || iv_len != 16 || cap < (len / 16 + 1) * 16) return -1;
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    int32_t result = -1;
    int first = 0, last = 0;
    if (ctx && EVP_EncryptInit_ex(ctx, EVP_aes_128_cbc(), NULL, key, iv) == 1 &&
        EVP_EncryptUpdate(ctx, out, &first, in, (int)len) == 1 && EVP_EncryptFinal_ex(ctx, out + first, &last) == 1) {
        result = first + last;
    }
    EVP_CIPHER_CTX_free(ctx);
    return result;
}

int32_t bs_gcm_seal(const uint8_t *key, size_t key_len, const uint8_t *iv, size_t iv_len, const uint8_t *in, size_t len,
                    uint8_t *out, size_t cap, uint8_t *tag, size_t tag_len) {
    if (key_len != 16 || tag_len != 16 || cap < len) return -1;
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    int32_t result = -1;
    int first = 0, last = 0;
    if (ctx && EVP_EncryptInit_ex(ctx, EVP_aes_128_gcm(), NULL, NULL, NULL) == 1 &&
        EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, (int)iv_len, NULL) == 1 &&
        EVP_EncryptInit_ex(ctx, NULL, NULL, key, iv) == 1 && EVP_EncryptUpdate(ctx, out, &first, in, (int)len) == 1 &&
        EVP_EncryptFinal_ex(ctx, out + first, &last) == 1 &&
        EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_GET_TAG, 16, tag) == 1) {
        result = first + last;
    }
    EVP_CIPHER_CTX_free(ctx);
    return result;
}

int32_t bs_gcm_open(const uint8_t *key, size_t key_len, const uint8_t *iv, size_t iv_len, const uint8_t *in, size_t len,
                    const uint8_t *tag, size_t tag_len, uint8_t *out, size_t cap) {
    if (key_len != 16 || tag_len != 16 || cap < len) return -1;
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    int32_t result = -1;
    int first = 0, last = 0;
    if (ctx && EVP_DecryptInit_ex(ctx, EVP_aes_128_gcm(), NULL, NULL, NULL) == 1 &&
        EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, (int)iv_len, NULL) == 1 &&
        EVP_DecryptInit_ex(ctx, NULL, NULL, key, iv) == 1 && EVP_DecryptUpdate(ctx, out, &first, in, (int)len) == 1 &&
        EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_TAG, 16, (void *)tag) == 1 &&
        EVP_DecryptFinal_ex(ctx, out + first, &last) == 1) {
        result = first + last;
    }
    EVP_CIPHER_CTX_free(ctx);
    return result;
}

// The address on this side of a connection, or on the other side, as text.
int32_t bs_fd_ip(int32_t fd, int32_t other_side, uint8_t *out, size_t cap) {
    struct sockaddr_in addr;
    socklen_t len = sizeof addr;
    int err = other_side ? getpeername(fd, (struct sockaddr *)&addr, &len) : getsockname(fd, (struct sockaddr *)&addr, &len);
    char text[INET_ADDRSTRLEN];
    if (err != 0 || addr.sin_family != AF_INET || !inet_ntop(AF_INET, &addr.sin_addr, text, sizeof text)) return -1;
    size_t size = strlen(text);
    if (size > cap) return -1;
    memcpy(out, text, size);
    return (int32_t)size;
}

// A stalled client must not hold a connection forever.
int32_t bs_fd_timeout(int32_t fd, uint32_t ms) {
    struct timeval tv = {.tv_sec = ms / 1000, .tv_usec = (ms % 1000) * 1000};
    if (setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv) != 0) return -1;
    return setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
}

int32_t bs_fd_send_buffer(int32_t fd, uint32_t bytes) {
    int size = (int)bytes;
    return setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof size);
}

// Client certificates are self-signed, so there is no chain to check. TLS still proves that the
// client holds the private key; the caller then looks the fingerprint up in its paired devices.
static int accept_any_cert(int ok, X509_STORE_CTX *ctx) {
    (void)ok;
    (void)ctx;
    return 1;
}

uint64_t bs_tls_new(const uint8_t *cert_pem, size_t cert_len, const uint8_t *key_pem, size_t key_len) {
    signal(SIGPIPE, SIG_IGN);
    SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
    X509 *cert = read_cert(cert_pem, cert_len);
    EVP_PKEY *key = read_key(key_pem, key_len);
    int ok = ctx && cert && key && SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION) == 1 &&
             SSL_CTX_use_certificate(ctx, cert) == 1 && SSL_CTX_use_PrivateKey(ctx, key) == 1;
    X509_free(cert);
    EVP_PKEY_free(key);
    if (!ok) {
        SSL_CTX_free(ctx);
        return 0;
    }
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, accept_any_cert);
    SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_OFF);
    SSL_CTX_set_options(ctx, SSL_OP_NO_TICKET);
    // OpenSSL 4 offers so many signature types that older TLS libraries hang up.
    SSL_CTX_set1_sigalgs_list(ctx, "RSA-PSS+SHA256:RSA+SHA256:ECDSA+SHA256");
    SSL_CTX_set1_client_sigalgs_list(ctx, "RSA-PSS+SHA256:RSA+SHA256:ECDSA+SHA256");
    return (uint64_t)(uintptr_t)ctx;
}

// Returns the connection, or 0. `has_peer` is 1 when the client sent a certificate, and then
// `fingerprint` holds its SHA-256.
uint64_t bs_tls_accept(uint64_t ctx, int32_t fd, uint8_t *fingerprint, size_t cap, uint32_t *has_peer) {
    *has_peer = 0;
    SSL *ssl = SSL_new((SSL_CTX *)(uintptr_t)ctx);
    if (!ssl) return 0;
    if (cap < 32 || SSL_set_fd(ssl, fd) != 1 || SSL_accept(ssl) != 1) {
        SSL_free(ssl);
        return 0;
    }
    X509 *peer = SSL_get1_peer_certificate(ssl);
    if (peer) {
        unsigned int size = 0;
        if (X509_digest(peer, EVP_sha256(), fingerprint, &size) == 1 && size == 32) *has_peer = 1;
        X509_free(peer);
    }
    return (uint64_t)(uintptr_t)ssl;
}

int32_t bs_tls_read(uint64_t conn, uint8_t *out, size_t cap) {
    return SSL_read((SSL *)(uintptr_t)conn, out, (int)cap);
}

int32_t bs_tls_write(uint64_t conn, const uint8_t *data, size_t len) {
    return SSL_write((SSL *)(uintptr_t)conn, data, (int)len);
}

void bs_tls_close(uint64_t conn) {
    SSL *ssl = (SSL *)(uintptr_t)conn;
    SSL_shutdown(ssl);
    SSL_free(ssl);
}
