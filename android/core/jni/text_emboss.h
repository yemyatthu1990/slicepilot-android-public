#pragma once

#include <string>
#include <vector>

#include "libslic3r/TriangleMesh.hpp"

namespace slicepilot {

struct TextModifierSpec {
    // Target ModelObject index, or -1 for the whole model (object 0).
    int part_index = -1;
    std::string text;
    std::string font_path;
    float size_mm = 10.0f;
    float depth_mm = 1.0f;
    // true = engrave (NEGATIVE_VOLUME), false = emboss (MODEL_PART).
    bool engrave = true;
    // 0 = inherit parent object's filament; 1..N = explicit 1-based extruder slot.
    int extruder = 0;
    // Column-major 4x4 transform relative to the target object's raw bbox center (pivot),
    // mapping text-local coordinates (centered X/Y in mm, Z along outward normal) into
    // centered object space before the object's pose linear transform is applied.
    float matrix[16] = {
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
    };
};

// Embed/overshoot margin (mm) so raised text fuses cleanly into the solid wall and
// engraved negative volumes cleanly break through the outer surface without coplanar artifacts.
constexpr float kTextSurfaceOverlapMm = 0.25f;

// Build a watertight, outward-oriented triangle mesh for UTF-8 `text` rendered with `font_path`.
// The mesh is centered at X=0, Y=0 in millimeters and spans Z in [z_min_mm, z_max_mm].
bool build_text_mesh(const std::string &text,
                     const std::string &font_path,
                     float size_mm,
                     float z_min_mm,
                     float z_max_mm,
                     indexed_triangle_set &out_its,
                     std::string &err);

// Build flat-shaded preview buffers (positions, normals, indices, bbox[6]) for OpenGL rendering.
// For emboss (engrave=false), Z spans [-kTextSurfaceOverlapMm, +depth_mm].
// For engrave (engrave=true), Z spans [-depth_mm, +0.12f] so the carved footprint renders cleanly
// on top of the surface in the 3D preview without Z-fighting.
bool build_text_preview_arrays(const std::string &text,
                               const std::string &font_path,
                               float size_mm,
                               float depth_mm,
                               bool engrave,
                               std::vector<float> &positions,
                               std::vector<float> &normals,
                               std::vector<int> &indices,
                               float bbox[6],
                               std::string &err);

} // namespace slicepilot
