// SlicePilot — platform-neutral C++ engine façade (Phase 2 of ios/PORTING.md).
//
// Shared entry point over core/libslic3r and core/jni/preview_parse.cpp with zero JNI or
// Android-specific dependencies. Used directly by the iOS SwiftPM target (SliceCore ->
// libslice_core_ios.a) and designed to match the exact behaviour of core/jni/slice_jni.cpp.

#pragma once

#include <string>
#include <vector>

namespace slicepilot {

using SliceProgressFn = void (*)(int step, const char *text, int percent, void *context);

struct PreviewMeshResult {
    bool ok = false;
    std::string error;
    std::vector<float> positions;
    std::vector<float> normals;
    std::vector<int> indices;
    std::vector<float> bbox;         // 6 floats: minX, minY, minZ, maxX, maxY, maxZ
    std::vector<float> partRows;     // 10 floats per part (MeshPart.rowFloats)
    std::vector<std::string> partNames;
    std::vector<int> triExt;         // 1-based extruder per triangle (optional)
};

bool isLoaded();

bool initialize(const std::string &dataDir, const std::string &resDir);

std::string version();
std::string lastError();

std::string printersJson();
std::string filamentsJson();
std::string processesJson();
std::string compatiblePrintersJson();
std::string compatibleProcessesJson();
std::string compatibleFilamentsJson();

bool selectPrinter(const std::string &printerName);
bool selectProcess(const std::string &processName);

std::string inspectModel(const std::string &modelPath);

PreviewMeshResult parsePreview(const std::string &modelPath, int targetTris);

bool slice(const std::string &modelPath,
           const std::string &iniConfig,
           const std::string &outPath,
           SliceProgressFn onProgress,
           void *context);

bool sliceWithPreset(const std::string &modelPath,
                     const std::string &printerName,
                     const std::string &filamentName,
                     const std::string &processName,
                     const std::string &outPath,
                     SliceProgressFn onProgress,
                     void *context);

bool sliceWithOverrides(const std::string &modelPath,
                        const std::string &printerName,
                        const std::string &filamentName,
                        const std::string &processName,
                        const std::string &overridesIni,
                        const std::string &supportFilamentName,
                        const std::string &outPath,
                        SliceProgressFn onProgress,
                        void *context);

void cancel();
bool isRunning();

void setModelTransform(float rotX,
                       float rotY,
                       float rotZ,
                       bool mirrorX,
                       bool mirrorY,
                       bool mirrorZ,
                       float offsetX,
                       float offsetY);

void setPartPoses(const float *poses, int rowCount);

}  // namespace slicepilot
