#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define TR_P256_MAX_KEYS 256

static pthread_mutex_t g_keys_lock = PTHREAD_MUTEX_INITIALIZER;
static SecKeyRef g_keys[TR_P256_MAX_KEYS];

static SecKeyRef tr_p256_get_retained(int32_t handle) {
    if (handle < 1 || handle > TR_P256_MAX_KEYS) return NULL;
    pthread_mutex_lock(&g_keys_lock);
    SecKeyRef k = g_keys[handle - 1];
    if (k != NULL) CFRetain(k);
    pthread_mutex_unlock(&g_keys_lock);
    return k;
}

static CFDictionaryRef tr_p256_key_attrs(CFTypeRef key_class) {
    int bits = 256;
    CFNumberRef bits_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &bits);
    if (bits_num == NULL) return NULL;
    const void *keys[3] = {kSecAttrKeyType, kSecAttrKeySizeInBits, kSecAttrKeyClass};
    const void *vals[3] = {kSecAttrKeyTypeECSECPrimeRandom, bits_num, key_class};
    CFIndex count = (key_class != NULL) ? 3 : 2;
    CFDictionaryRef dict = CFDictionaryCreate(
        kCFAllocatorDefault, keys, vals, count,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFRelease(bits_num);
    return dict;
}

int32_t tr_p256_keypair_new(uint8_t *pub65_out) {
    if (pub65_out == NULL) return -1;
    CFDictionaryRef attrs = tr_p256_key_attrs(NULL);
    if (attrs == NULL) return -1;

    SecKeyRef priv = SecKeyCreateRandomKey(attrs, NULL);
    CFRelease(attrs);
    if (priv == NULL) return -1;

    SecKeyRef pub = SecKeyCopyPublicKey(priv);
    CFDataRef pub_data = (pub != NULL) ? SecKeyCopyExternalRepresentation(pub, NULL) : NULL;
    if (pub != NULL) CFRelease(pub);

    if (pub_data == NULL || CFDataGetLength(pub_data) != 65 ||
        CFDataGetBytePtr(pub_data)[0] != 0x04) {
        if (pub_data != NULL) CFRelease(pub_data);
        CFRelease(priv);
        return -1;
    }
    memcpy(pub65_out, CFDataGetBytePtr(pub_data), 65);
    CFRelease(pub_data);

    int32_t handle = -1;
    pthread_mutex_lock(&g_keys_lock);
    for (int32_t i = 0; i < TR_P256_MAX_KEYS; i++) {
        if (g_keys[i] == NULL) {
            g_keys[i] = priv;
            handle = i + 1;
            break;
        }
    }
    pthread_mutex_unlock(&g_keys_lock);
    if (handle < 0) CFRelease(priv);
    return handle;
}

void tr_p256_keypair_free(int32_t handle) {
    if (handle < 1 || handle > TR_P256_MAX_KEYS) return;
    pthread_mutex_lock(&g_keys_lock);
    SecKeyRef k = g_keys[handle - 1];
    g_keys[handle - 1] = NULL;
    pthread_mutex_unlock(&g_keys_lock);
    if (k != NULL) CFRelease(k);
}

int32_t tr_p256_sign_sha256(
    int32_t handle,
    const uint8_t *msg,
    size_t msg_len,
    uint8_t *sig_out,
    size_t sig_cap
) {
    if (sig_out == NULL || (msg == NULL && msg_len > 0)) return -1;
    SecKeyRef priv = tr_p256_get_retained(handle);
    if (priv == NULL) return -1;

    static const uint8_t empty = 0;
    CFDataRef msg_data = CFDataCreate(
        kCFAllocatorDefault, msg_len > 0 ? msg : &empty, (CFIndex)msg_len);
    if (msg_data == NULL) {
        CFRelease(priv);
        return -1;
    }
    CFDataRef sig = SecKeyCreateSignature(
        priv, kSecKeyAlgorithmECDSASignatureMessageX962SHA256, msg_data, NULL);
    CFRelease(msg_data);
    CFRelease(priv);
    if (sig == NULL) return -1;

    CFIndex sig_len = CFDataGetLength(sig);
    if (sig_len <= 0 || (size_t)sig_len > sig_cap) {
        CFRelease(sig);
        return -1;
    }
    memcpy(sig_out, CFDataGetBytePtr(sig), (size_t)sig_len);
    CFRelease(sig);
    return (int32_t)sig_len;
}

int32_t tr_p256_ecdh(int32_t handle, const uint8_t *peer_pub65, uint8_t *shared32_out) {
    if (peer_pub65 == NULL || shared32_out == NULL || peer_pub65[0] != 0x04) return -1;
    SecKeyRef priv = tr_p256_get_retained(handle);
    if (priv == NULL) return -1;

    CFDictionaryRef attrs = tr_p256_key_attrs(kSecAttrKeyClassPublic);
    CFDataRef peer_data = CFDataCreate(kCFAllocatorDefault, peer_pub65, 65);
    SecKeyRef peer_pub = (attrs != NULL && peer_data != NULL)
        ? SecKeyCreateWithData(peer_data, attrs, NULL)
        : NULL;
    if (attrs != NULL) CFRelease(attrs);
    if (peer_data != NULL) CFRelease(peer_data);

    CFDictionaryRef params = CFDictionaryCreate(
        kCFAllocatorDefault, NULL, NULL, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDataRef shared = (peer_pub != NULL && params != NULL)
        ? SecKeyCopyKeyExchangeResult(
              priv, kSecKeyAlgorithmECDHKeyExchangeStandard, peer_pub, params, NULL)
        : NULL;
    if (params != NULL) CFRelease(params);
    if (peer_pub != NULL) CFRelease(peer_pub);
    CFRelease(priv);

    if (shared == NULL || CFDataGetLength(shared) != 32) {
        if (shared != NULL) CFRelease(shared);
        return -1;
    }
    memcpy(shared32_out, CFDataGetBytePtr(shared), 32);
    CFRelease(shared);
    return 32;
}

static SecKeyAlgorithm tr_select_verify_alg(uint8_t hash_alg, uint8_t sig_alg) {
    if (sig_alg == 3) {
        // ECDSA (RFC 5246 §7.4.1.4.1)
        if (hash_alg == 4) return kSecKeyAlgorithmECDSASignatureMessageX962SHA256;
        if (hash_alg == 5) return kSecKeyAlgorithmECDSASignatureMessageX962SHA384;
        if (hash_alg == 6) return kSecKeyAlgorithmECDSASignatureMessageX962SHA512;
        return NULL;
    }
    if (sig_alg == 1) {
        // RSA PKCS#1 v1.5
        if (hash_alg == 4) return kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256;
        if (hash_alg == 5) return kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA384;
        if (hash_alg == 6) return kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA512;
        return NULL;
    }
    if (hash_alg == 8) {
        // RSA-PSS (RFC 8446 §4.2.3: 0x0804..0x0806 rsae, 0x0809..0x080b pss)
        if (sig_alg == 4 || sig_alg == 9) return kSecKeyAlgorithmRSASignatureMessagePSSSHA256;
        if (sig_alg == 5 || sig_alg == 10) return kSecKeyAlgorithmRSASignatureMessagePSSSHA384;
        if (sig_alg == 6 || sig_alg == 11) return kSecKeyAlgorithmRSASignatureMessagePSSSHA512;
        return NULL;
    }
    return NULL;
}

int32_t tr_p256_verify_cert_sig(
    const uint8_t *cert_der,
    size_t cert_len,
    uint8_t hash_alg,
    uint8_t sig_alg,
    const uint8_t *msg,
    size_t msg_len,
    const uint8_t *sig,
    size_t sig_len
) {
    if (cert_der == NULL || cert_len == 0 || sig == NULL || sig_len == 0) {
        return -1;
    }
    if (msg == NULL && msg_len > 0) {
        return -1;
    }

    SecKeyAlgorithm alg = tr_select_verify_alg(hash_alg, sig_alg);
    if (alg == NULL) {
        return -2;
    }

    CFDataRef cert_data = CFDataCreate(kCFAllocatorDefault, cert_der, (CFIndex)cert_len);
    if (cert_data == NULL) {
        return -4;
    }
    SecCertificateRef cert = SecCertificateCreateWithData(kCFAllocatorDefault, cert_data);
    CFRelease(cert_data);
    if (cert == NULL) {
        return -3;
    }

    SecKeyRef pub_key = SecCertificateCopyKey(cert);
    CFRelease(cert);
    if (pub_key == NULL) {
        return -3;
    }

    if (!SecKeyIsAlgorithmSupported(pub_key, kSecKeyOperationTypeVerify, alg)) {
        CFRelease(pub_key);
        return -5;
    }

    static const uint8_t empty = 0;
    CFDataRef msg_data = CFDataCreate(
        kCFAllocatorDefault, msg_len > 0 ? msg : &empty, (CFIndex)msg_len);
    CFDataRef sig_data = CFDataCreate(kCFAllocatorDefault, sig, (CFIndex)sig_len);
    if (msg_data == NULL || sig_data == NULL) {
        if (msg_data != NULL) CFRelease(msg_data);
        if (sig_data != NULL) CFRelease(sig_data);
        CFRelease(pub_key);
        return -4;
    }

    CFErrorRef err = NULL;
    Boolean ok = SecKeyVerifySignature(pub_key, alg, msg_data, sig_data, &err);
    if (err != NULL) CFRelease(err);
    CFRelease(msg_data);
    CFRelease(sig_data);
    CFRelease(pub_key);

    return ok ? 1 : 0;
}
