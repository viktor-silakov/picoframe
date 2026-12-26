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
