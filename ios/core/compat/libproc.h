// iOS stand-in for the macOS <libproc.h>, which the iPhoneOS SDK does not ship.
//
// core/libslic3r/utils.cpp includes <libproc.h> under `#ifdef __APPLE__` (not `#ifdef __APPLE__`
// *and* macOS-only) and uses proc_pidpath() / PROC_PIDPATHINFO_MAXSIZE in get_path_of_current_exe().
// The vendored tree stays byte-for-byte upstream so it can be re-synced, so the missing SDK header
// is supplied here instead of patching libslic3r - the iOS equivalent of core/stubs/, which does the
// same job for the Android build.
//
// Declarations match the macOS prototype (int, void*, uint32_t) so the same translation unit compiles
// against either the real macOS header or this one.

#ifndef SLICEPILOT_IOS_COMPAT_LIBPROC_H
#define SLICEPILOT_IOS_COMPAT_LIBPROC_H

#include <stdint.h>

#define PROC_PIDPATHINFO_MAXSIZE 4096

#ifdef __cplusplus
extern "C" {
#endif

// Implemented in ios_stubs.cpp next to this header (see the note there for what it returns).
int proc_pidpath(int pid, void* buffer, uint32_t bufsize);

#ifdef __cplusplus
}
#endif

#endif  // SLICEPILOT_IOS_COMPAT_LIBPROC_H
