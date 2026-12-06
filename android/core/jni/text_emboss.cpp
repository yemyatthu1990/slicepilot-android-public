#include "text_emboss.h"

#include <algorithm>
#include <cfloat>
#include <cmath>
#include <memory>
#include <mutex>
#include <unordered_map>

#include "libslic3r/Emboss.hpp"
#include "libslic3r/TextConfiguration.hpp"

namespace slicepilot {

namespace {

std::mutex g_font_cache_mutex;
std::unordered_map<std::string, std::shared_ptr<const Slic3r::Emboss::FontFile>> g_font_cache;

std::shared_ptr<const Slic3r::Emboss::FontFile> load_cached_font(const std::string &font_path, std::string &err) {
    if (font_path.empty()) {
        err = "Font path is empty";
        return nullptr;
    }
    {
        std::lock_guard<std::mutex> lock(g_font_cache_mutex);
        auto it = g_font_cache.find(font_path);
        if (it != g_font_cache.end()) return it->second;
    }
    std::unique_ptr<Slic3r::Emboss::FontFile> loaded = Slic3r::Emboss::create_font_file(font_path.c_str());
    if (!loaded) {
        err = "Failed to load font: " + font_path;
        return nullptr;
    }
    std::shared_ptr<const Slic3r::Emboss::FontFile> shared(std::move(loaded));
    {
        std::lock_guard<std::mutex> lock(g_font_cache_mutex);
        auto [it, inserted] = g_font_cache.emplace(font_path, shared);
        return it->second;
    }
}

} // namespace

bool build_text_mesh(const std::string &text,
                     const std::string &font_path,
                     float size_mm,
                     float z_min_mm,
                     float z_max_mm,
                     indexed_triangle_set &out_its,
                     std::string &err) {
    out_its.vertices.clear();
    out_its.indices.clear();

    if (text.empty()) {
        err = "Text is empty";
        return false;
    }
    if (!std::isfinite(size_mm) || !std::isfinite(z_min_mm) || !std::isfinite(z_max_mm)) {
        err = "Non-finite text parameters";
        return false;
    }
    const float clamped_size = std::clamp(size_mm, 2.0f, 200.0f);
    const float thickness = z_max_mm - z_min_mm;
    if (thickness <= 0.05f) {
        err = "Text thickness must be positive";
        return false;
    }

    auto font_file = load_cached_font(font_path, err);
    if (!font_file) return false;

    Slic3r::Emboss::FontFileWithCache font_with_cache;
    font_with_cache.font_file = font_file;
    font_with_cache.cache = std::make_shared<Slic3r::Emboss::Glyphs>();

    Slic3r::FontProp prop(clamped_size);
    prop.align = Slic3r::FontProp::Align(
        Slic3r::FontProp::HorizontalAlign::center,
        Slic3r::FontProp::VerticalAlign::center);

    Slic3r::HealedExPolygons shapes = Slic3r::Emboss::text2shapes(font_with_cache, text.c_str(), prop);
    if (shapes.expolygons.empty()) {
        err = "No printable glyphs generated for text";
        return false;
    }

    const double scale = Slic3r::Emboss::get_text_shape_scale(prop, *font_file);
    if (!std::isfinite(scale) || scale <= 0.0) {
        err = "Invalid font shape scale";
        return false;
    }

    // Emboss::polygons2model emits front vertices (z=0) as CCW (+Z outward) and back vertices
    // (z=m_depth) as CW (-Z outward), so m_depth must be negative for outward normals.
    auto proj_z = std::make_unique<Slic3r::Emboss::ProjectZ>(-static_cast<double>(thickness) / scale);
    Slic3r::Emboss::ProjectScale proj(std::move(proj_z), scale);

    indexed_triangle_set its = Slic3r::Emboss::polygons2model(shapes.expolygons, proj);
    if (its.vertices.empty() || its.indices.empty()) {
        err = "Text triangulation returned empty mesh";
        return false;
    }

    // Shift Z from [-thickness, 0] into [z_min_mm, z_max_mm].
    for (Slic3r::Vec3f &v : its.vertices) {
        v.z() += z_max_mm;
    }

    // Guarantee positive outward signed volume for both MODEL_PART and NEGATIVE_VOLUME slicing.
    if (Slic3r::its_volume(its) < 0.0f) {
        Slic3r::its_flip_triangles(its);
    }

    out_its = std::move(its);
    return true;
}

bool build_text_preview_arrays(const std::string &text,
                               const std::string &font_path,
                               float size_mm,
                               float depth_mm,
                               bool engrave,
                               std::vector<float> &positions,
                               std::vector<float> &normals,
                               std::vector<int> &indices,
                               float bbox[6],
                               std::string &err) {
    positions.clear();
    normals.clear();
    indices.clear();

    const float d = std::clamp(std::isfinite(depth_mm) ? depth_mm : 1.0f, 0.2f, 20.0f);
    const float z_min = engrave ? -d : -kTextSurfaceOverlapMm;
    const float z_max = engrave ? 0.12f : d;

    indexed_triangle_set its;
    if (!build_text_mesh(text, font_path, size_mm, z_min, z_max, its, err)) {
        return false;
    }

    // Emit flat per-triangle vertices/normals so 90-degree letter sidewalls stay crisp in OpenGL.
    const size_t tri_count = its.indices.size();
    positions.reserve(tri_count * 9);
    normals.reserve(tri_count * 9);
    indices.reserve(tri_count * 3);

    float mn[3] = {FLT_MAX, FLT_MAX, FLT_MAX};
    float mx[3] = {-FLT_MAX, -FLT_MAX, -FLT_MAX};
    int out_v = 0;

    for (const Slic3r::Vec3i32 &tri : its.indices) {
        if (tri.x() < 0 || tri.y() < 0 || tri.z() < 0) continue;
        const size_t i0 = static_cast<size_t>(tri.x());
        const size_t i1 = static_cast<size_t>(tri.y());
        const size_t i2 = static_cast<size_t>(tri.z());
        if (i0 >= its.vertices.size() || i1 >= its.vertices.size() || i2 >= its.vertices.size()) continue;

        const Slic3r::Vec3f &p0 = its.vertices[i0];
        const Slic3r::Vec3f &p1 = its.vertices[i1];
        const Slic3r::Vec3f &p2 = its.vertices[i2];

        const Slic3r::Vec3f n_raw = (p1 - p0).cross(p2 - p0);
        const float n_len = n_raw.norm();
        if (n_len < 1e-8f) continue;
        const Slic3r::Vec3f n = n_raw / n_len;

        const Slic3r::Vec3f pts[3] = {p0, p1, p2};
        for (int k = 0; k < 3; ++k) {
            positions.push_back(pts[k].x());
            positions.push_back(pts[k].y());
            positions.push_back(pts[k].z());
            normals.push_back(n.x());
            normals.push_back(n.y());
            normals.push_back(n.z());
            indices.push_back(out_v++);

            mn[0] = std::min(mn[0], pts[k].x());
            mn[1] = std::min(mn[1], pts[k].y());
            mn[2] = std::min(mn[2], pts[k].z());
            mx[0] = std::max(mx[0], pts[k].x());
            mx[1] = std::max(mx[1], pts[k].y());
            mx[2] = std::max(mx[2], pts[k].z());
        }
    }

    if (indices.empty()) {
        err = "Text mesh contained only degenerate triangles";
        return false;
    }

    bbox[0] = mn[0];
    bbox[1] = mn[1];
    bbox[2] = mn[2];
    bbox[3] = mx[0];
    bbox[4] = mx[1];
    bbox[5] = mx[2];
    return true;
}

} // namespace slicepilot
