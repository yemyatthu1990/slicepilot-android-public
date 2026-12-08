#ifndef SLICEPILOT_IOS_COMPAT_OPENSSL_MD5_H
#define SLICEPILOT_IOS_COMPAT_OPENSSL_MD5_H

#include <stddef.h>
#include <CommonCrypto/CommonDigest.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifndef MD5_DIGEST_LENGTH
#define MD5_DIGEST_LENGTH CC_MD5_DIGEST_LENGTH
#endif

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

typedef CC_MD5_CTX MD5_CTX;

static inline int MD5_Init(MD5_CTX *c) {
    return CC_MD5_Init(c);
}

static inline int MD5_Update(MD5_CTX *c, const void *data, size_t len) {
    return CC_MD5_Update(c, data, (CC_LONG)len);
}

static inline int MD5_Final(unsigned char *md, MD5_CTX *c) {
    return CC_MD5_Final(md, c);
}

#pragma clang diagnostic pop

#ifdef __cplusplus
}
#endif

#endif // SLICEPILOT_IOS_COMPAT_OPENSSL_MD5_H
