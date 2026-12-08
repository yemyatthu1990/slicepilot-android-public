// SlicePilot iOS — SwiftPM C++ target anchor.
//
// All real `slicepilot::*` implementations live in `ios/core/slice_engine.cpp`, compiled into
// `ios/core/build/libslice_core_ios.a` and linked by `ios/Package.swift`. SwiftPM requires
// at least one source file in a C++ target, so this TU stays as a thin anchor.

#include "include/slicepilot_core.hpp"

namespace slicepilot {

void _sliceCoreSwiftPmAnchor() {}

}  // namespace slicepilot
