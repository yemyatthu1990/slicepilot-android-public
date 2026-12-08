# CMake toolchain file: compile C/C++ for arm64-apple-ios on EITHER macOS (Xcode) or Linux (xtool).
#
# Override on the command line when needed:
#   cmake -DTOOLCHAIN_BIN=/path/to/bin -DIOS_SDK=/path/to/iPhoneOS.sdk ...

if(CMAKE_HOST_SYSTEM_NAME STREQUAL "Darwin")
  if(NOT IOS_SDK)
    execute_process(
      COMMAND xcrun --sdk iphoneos --show-sdk-path
      OUTPUT_VARIABLE _xcrun_sdk
      OUTPUT_STRIP_TRAILING_WHITESPACE
      RESULT_VARIABLE _xcrun_rc)
    if(NOT _xcrun_rc EQUAL 0 OR NOT IS_DIRECTORY "${_xcrun_sdk}")
      message(FATAL_ERROR "xcrun --sdk iphoneos --show-sdk-path failed; ensure Xcode CLI tools are installed.")
    endif()
    set(IOS_SDK "${_xcrun_sdk}" CACHE PATH "iPhoneOS SDK path")
  endif()
  if(NOT CMAKE_C_COMPILER)
    execute_process(COMMAND xcrun --sdk iphoneos --find clang OUTPUT_VARIABLE _xc_cc OUTPUT_STRIP_TRAILING_WHITESPACE)
    set(CMAKE_C_COMPILER "${_xc_cc}" CACHE FILEPATH "C compiler")
  endif()
  if(NOT CMAKE_CXX_COMPILER)
    execute_process(COMMAND xcrun --sdk iphoneos --find clang++ OUTPUT_VARIABLE _xc_cxx OUTPUT_STRIP_TRAILING_WHITESPACE)
    set(CMAKE_CXX_COMPILER "${_xc_cxx}" CACHE FILEPATH "C++ compiler")
  endif()
  if(NOT CMAKE_ASM_COMPILER)
    set(CMAKE_ASM_COMPILER "${CMAKE_C_COMPILER}" CACHE FILEPATH "Assembler")
  endif()
  if(NOT CMAKE_AR)
    execute_process(COMMAND xcrun --sdk iphoneos --find ar OUTPUT_VARIABLE _xc_ar OUTPUT_STRIP_TRAILING_WHITESPACE)
    set(CMAKE_AR "${_xc_ar}" CACHE FILEPATH "Archiver")
  endif()
  if(NOT CMAKE_RANLIB)
    execute_process(COMMAND xcrun --sdk iphoneos --find ranlib OUTPUT_VARIABLE _xc_ranlib OUTPUT_STRIP_TRAILING_WHITESPACE)
    set(CMAKE_RANLIB "${_xc_ranlib}" CACHE FILEPATH "Ranlib")
  endif()
  if(NOT CMAKE_INSTALL_NAME_TOOL)
    execute_process(COMMAND xcrun --sdk iphoneos --find install_name_tool OUTPUT_VARIABLE _xc_int OUTPUT_STRIP_TRAILING_WHITESPACE)
    set(CMAKE_INSTALL_NAME_TOOL "${_xc_int}" CACHE FILEPATH "install_name_tool")
  endif()
else()
  if(NOT TOOLCHAIN_BIN)
    set(TOOLCHAIN_BIN "$ENV{HOME}/.local/bin" CACHE PATH "Directory holding clang/clang++/llvm-ar")
  endif()

  if(NOT IOS_SDK)
    file(GLOB _sdk_candidates
         "$ENV{HOME}/.swiftpm/swift-sdks/darwin.artifactbundle/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS*.sdk")
    if(NOT _sdk_candidates)
      message(FATAL_ERROR
        "No iPhoneOS SDK found under $ENV{HOME}/.swiftpm/swift-sdks/darwin.artifactbundle "
        "(set -DIOS_SDK=/path/to/iPhoneOS<ver>.sdk)")
    endif()
    list(SORT _sdk_candidates)
    foreach(_sdk IN LISTS _sdk_candidates)
      set(IOS_SDK "${_sdk}")
    endforeach()
    set(IOS_SDK "${IOS_SDK}" CACHE PATH "iPhoneOS SDK path")
  endif()

  set(CMAKE_C_COMPILER "${TOOLCHAIN_BIN}/clang" CACHE FILEPATH "C compiler")
  set(CMAKE_CXX_COMPILER "${TOOLCHAIN_BIN}/clang++" CACHE FILEPATH "C++ compiler")
  set(CMAKE_ASM_COMPILER "${TOOLCHAIN_BIN}/clang" CACHE FILEPATH "Assembler")

  if(EXISTS "${TOOLCHAIN_BIN}/llvm-ar")
    set(CMAKE_AR "${TOOLCHAIN_BIN}/llvm-ar" CACHE FILEPATH "Archiver")
    set(CMAKE_RANLIB "${TOOLCHAIN_BIN}/llvm-ranlib" CACHE FILEPATH "Ranlib")
  endif()

  if(NOT CMAKE_INSTALL_NAME_TOOL)
    set(CMAKE_INSTALL_NAME_TOOL "${CMAKE_CURRENT_LIST_DIR}/bin/install_name_tool"
        CACHE FILEPATH "install_name_tool (stub on Linux, real tool on macOS)")
  endif()
endif()

set(CMAKE_SYSTEM_NAME iOS)
set(CMAKE_SYSTEM_VERSION 17.0)
set(CMAKE_OSX_DEPLOYMENT_TARGET 17.0 CACHE STRING "Minimum iOS deployment target")
set(CMAKE_OSX_SYSROOT "${IOS_SDK}" CACHE PATH "iOS sysroot passed to clang")

if(CMAKE_HOST_SYSTEM_NAME STREQUAL "Darwin")
  set(CMAKE_OSX_ARCHITECTURES "arm64" CACHE STRING "Target iOS architecture")
  set(_sp_flags "-miphoneos-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET}")
else()
  set(CMAKE_OSX_ARCHITECTURES "" CACHE STRING "Set via -target instead of -arch")
  set(_sp_target "arm64-apple-ios${CMAKE_OSX_DEPLOYMENT_TARGET}")
  set(_sp_flags "-target ${_sp_target} -miphoneos-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET}")
endif()
set(CMAKE_SYSTEM_PROCESSOR arm64)
set(CMAKE_C_FLAGS_INIT "${_sp_flags}")
set(CMAKE_CXX_FLAGS_INIT "${_sp_flags}")
set(CMAKE_ASM_FLAGS_INIT "${_sp_flags}")

# Static-library try-compiles avoid requiring a signed iOS bundle during CMake configure.
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)

set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY CACHE STRING "Search headers in CMAKE_FIND_ROOT_PATH only")
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY CACHE STRING "Search libraries in CMAKE_FIND_ROOT_PATH only")
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE BOTH CACHE STRING "Search both rooted and unrooted for packages")
set(CMAKE_FIND_ROOT_PATH "${IOS_SDK}")
if(IS_DIRECTORY "${CMAKE_CURRENT_LIST_DIR}/prefix/ios-arm64")
  set(CMAKE_FIND_ROOT_PATH "${CMAKE_FIND_ROOT_PATH};${CMAKE_CURRENT_LIST_DIR}/prefix/ios-arm64")
endif()

message(STATUS "iOS toolchain: ${CMAKE_CXX_COMPILER}")
message(STATUS "iOS sysroot:   ${IOS_SDK}")
