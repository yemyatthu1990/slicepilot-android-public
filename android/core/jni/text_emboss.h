#pragma once

#include <string>
#include <vector>

#include "libslic3r/Point.hpp"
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

// Preview engraving footprint sits this far above the surface so it renders without Z-fighting.
constexpr float kTextPreviewEngraveLiftMm = 0.12f;

// How well a stamp fits the surface under it, measured by the same rays that wrap the text
// onto the model. Lengths are in text-local units (mm at the pose the stamp was placed with).
struct TextFitReport {
    // True when the surface under the text is curved and the mesh was wrapped onto it.
    bool conformed = false;
    // Probe rays cast (one per text vertex) and how many found no surface under the text,
    // i.e. the text hangs past the edge of the face.
    int samples = 0;
    int off_surface = 0;
    // Largest distance between the surface and the plane the text was placed on.
    float max_sag_mm = 0.0f;
    // Smallest cos(angle) between the surface normal and the text normal (1 = flat).
    float min_normal_z = 1.0f;
    // Thinnest wall measured under the text along the text normal; < 0 when unknown.
    float min_wall_mm = -1.0f;

    void to_array(float out[6]) const;
};

// Triangles of the target model expressed in text-local coordinates, pre-filtered to those that
// can lie under the text footprint.
class TextSurface {
public:
    // Footprint is the text's XY bounding box; reach_up/reach_down bound the probe along Z.
    TextSurface(float min_x, float min_y, float max_x, float max_y, float reach_up, float reach_down);

    // Add one triangle (text-local). Pass `flip` when the source transform mirrors (det < 0) so
    // the winding, and with it the outward normal, stays correct.
    void add(const Slic3r::Vec3d &a, const Slic3r::Vec3d &b, const Slic3r::Vec3d &c, bool flip);

    bool empty() const { return m_its.indices.empty(); }
    size_t size() const { return m_its.indices.size(); }
    float reach_up() const { return m_reach_up; }
    float reach_down() const { return m_reach_down; }
    const indexed_triangle_set &its() const { return m_its; }

private:
    float m_min_x, m_min_y, m_max_x, m_max_y;
    float m_reach_up, m_reach_down;
    indexed_triangle_set m_its;
};

// Build a watertight, outward-oriented triangle mesh for UTF-8 `text` rendered with `font_path`.
// The mesh is centered at X=0, Y=0 in millimeters and spans Z in [z_min_mm, z_max_mm].
bool build_text_mesh(const std::string &text,
                     const std::string &font_path,
                     float size_mm,
                     float z_min_mm,
                     float z_max_mm,
                     indexed_triangle_set &out_its,
                     std::string &err);

// Make an empty TextSurface sized for `text_its` (the flat mesh from build_text_mesh).
TextSurface make_text_surface(const indexed_triangle_set &text_its, float depth_mm);

// Wrap a flat text mesh onto `surface`: every vertex moves along text-local Z by the height of the
// surface under it, so raised text sits on curved faces and engravings keep the same depth.
// Flat surfaces are left untouched. Always fills `report`; returns false only when no surface at
// all lies under the text (the mesh is then left flat).
bool conform_text_mesh(indexed_triangle_set &text_its,
                       const TextSurface &surface,
                       float size_mm,
                       TextFitReport &report);

// Build flat-shaded preview buffers (positions, normals, indices, bbox[6]) for OpenGL rendering.
// For emboss (engrave=false), Z spans [-kTextSurfaceOverlapMm, +depth_mm].
// For engrave (engrave=true), Z spans [-depth_mm, +kTextPreviewEngraveLiftMm] so the carved
// footprint renders cleanly on top of the surface in the 3D preview without Z-fighting.
// When `surface_positions` is non-null the text is wrapped onto that mesh: raw model vertices
// (xyz floats) and triangle indices [index_begin, index_end), mapped to text-local by
// `raw_to_local` (column-major 4x4).
bool build_text_preview_arrays(const std::string &text,
                               const std::string &font_path,
                               float size_mm,
                               float depth_mm,
                               bool engrave,
                               const std::vector<float> *surface_positions,
                               const std::vector<int> *surface_indices,
                               size_t index_begin,
                               size_t index_end,
                               const double raw_to_local[16],
                               std::vector<float> &positions,
                               std::vector<float> &normals,
                               std::vector<int> &indices,
                               float bbox[6],
                               TextFitReport &report,
                               std::string &err);

} // namespace slicepilot
