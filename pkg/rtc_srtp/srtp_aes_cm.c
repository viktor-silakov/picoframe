#include <CommonCrypto/CommonCryptor.h>
#include <stddef.h>
#include <stdint.h>

/*
 * RFC 3711 §4.1.1 AES-128-CM in-place encryption/decryption using CommonCrypto
 * hardware-accelerated CTR mode (big-endian counter).
 *
 * Caller passes the 16-byte initial counter block iv16 (with iv16[14..15] == 0)
 * and len <= 65536 * 16 bytes so the 16-bit block counter never wraps into iv16[0..13].
 */
int32_t tr_srtp_aes_cm_xor(
    const uint8_t *key,
    const uint8_t *iv16,
    uint8_t *buf,
    size_t len
) {
    if (!key || !iv16 || !buf) {
        return -1;
    }
    if (len == 0) {
        return 0;
    }
    if (len > (size_t)65536 * 16) {
        return -2;
    }

    CCCryptorRef cryptor = NULL;
    CCCryptorStatus st = CCCryptorCreateWithMode(
        kCCEncrypt,
        kCCModeCTR,
        kCCAlgorithmAES,
        ccNoPadding,
        iv16,
        key,
        kCCKeySizeAES128,
        NULL,
        0,
        0,
        kCCModeOptionCTR_BE,
        &cryptor
    );
    if (st != kCCSuccess || !cryptor) {
        return -3;
    }

    size_t moved = 0;
    st = CCCryptorUpdate(cryptor, buf, len, buf, len, &moved);
    CCCryptorRelease(cryptor);
    if (st != kCCSuccess || moved != len) {
        return -4;
    }
    return 0;
}
