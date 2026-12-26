// Platform implementations the iOS build needs that are absent from the iPhoneOS SDK or
// from the desktop macOS Objective-C sources (`MacUtils.mm`, `Format/ModelIO.mm`) not compiled
// into the iOS static archive.

#include "libproc.h"

#include <CommonCrypto/CommonDigest.h>
#include <mach-o/dyld.h>
#include <openssl/md5.h>
#include <unistd.h>

#include <boost/locale/conversion.hpp>
#include <boost/locale/generator.hpp>

#include <algorithm>
#include <cctype>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <locale>
#include <string>

static_assert(sizeof(MD5_CTX) >= sizeof(CC_MD5_CTX),
              "OpenSSL MD5_CTX must be large enough to hold Apple CommonCrypto CC_MD5_CTX");

// 1. libproc: resolve our own executable path via _NSGetExecutablePath.
extern "C" int proc_pidpath(int pid, void *buffer, uint32_t bufsize) {
    if (buffer == nullptr || bufsize == 0) return 0;
    if (pid != 0 && pid != ::getpid()) return 0;

    uint32_t size = bufsize;
    if (_NSGetExecutablePath(static_cast<char *>(buffer), &size) != 0) return 0;
    return static_cast<int>(std::strlen(static_cast<const char *>(buffer)));
}

// 2. OpenSSL MD5 -> Apple CommonCrypto (libslic3r/utils.cpp + Format/bbs_3mf.cpp).
//    Both structs share the exact 92-byte layout (A, B, C, D, Nl, Nh, data[16], num).
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
extern "C" int MD5_Init(MD5_CTX *c) {
    return CC_MD5_Init(reinterpret_cast<CC_MD5_CTX *>(c));
}

extern "C" int MD5_Update(MD5_CTX *c, const void *data, size_t len) {
    const unsigned char *bytes = static_cast<const unsigned char *>(data);
    while (len > 0) {
        const CC_LONG chunk = len > 0x40000000u ? 0x40000000u : static_cast<CC_LONG>(len);
        if (!CC_MD5_Update(reinterpret_cast<CC_MD5_CTX *>(c), bytes, chunk)) return 0;
        bytes += chunk;
        len -= chunk;
    }
    return 1;
}

extern "C" int MD5_Final(unsigned char *md, MD5_CTX *c) {
    return CC_MD5_Final(md, reinterpret_cast<CC_MD5_CTX *>(c));
}
#pragma clang diagnostic pop

// 3. Desktop macOS helpers from MacUtils.mm and Format/ModelIO.mm.
namespace Slic3r {

bool is_macos_support_boost_add_file_log() {
    // Do not attempt desktop file logging into read-only sandbox paths on iOS.
    return false;
}

std::string make_temp_stl_with_modelio(const std::string & /*input_file*/) {
    // ModelIO .obj/.usdz conversion is macOS-only; iOS imports STL and 3MF natively.
    return {};
}

void delete_temp_file(const std::string &temp_file) {
    if (!temp_file.empty()) {
        std::remove(temp_file.c_str());
    }
}

}  // namespace Slic3r

// 4. Minimal boost::locale converter facet for `libslic3r/utils.cpp:normalize_utf8_nfc`.
//    iOS Boost is built without ICU/boost_locale; providing a concrete converter<char> facet
//    avoids std::bad_cast from std::use_facet inside boost::locale::normalize().
namespace boost {
namespace locale {

namespace {

class PassThroughConverter final : public converter<char> {
public:
    explicit PassThroughConverter(size_t refs = 0) : converter<char>(refs) {}

    std::string convert(conversion_type how, const char *begin, const char *end, int /*flags*/) const override {
        std::string out(begin, end);
        if (how == upper_case) {
            std::transform(out.begin(), out.end(), out.begin(),
                           [](unsigned char ch) { return static_cast<char>(std::toupper(ch)); });
        } else if (how == lower_case) {
            std::transform(out.begin(), out.end(), out.begin(),
                           [](unsigned char ch) { return static_cast<char>(std::tolower(ch)); });
        }
        return out;
    }
};

}  // namespace

template<>
std::locale::id detail::facet_id<converter<char>>::id{};

struct generator::data {};

generator::generator() : d(nullptr) {}
generator::~generator() = default;

std::locale generator::generate(const std::string & /*id*/) const {
    return std::locale(std::locale::classic(), new PassThroughConverter());
}

}  // namespace locale
}  // namespace boost

// 5. TBB's allocator on top of the system heap (Package.swift leaves libtbbmalloc.a out). The engine keeps its points
//    and clipping nodes there. TBB's own version holds on to freed memory for each thread, and iOS counts that as used
//    by the app and closes an app that uses too much: a big model took hundreds of MB more.
extern "C" void *scalable_malloc(size_t size) { return std::malloc(size); }
extern "C" void scalable_free(void *ptr) { std::free(ptr); }
