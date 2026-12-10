#include "text_emboss.h"

#include <algorithm>
#include <cfloat>
#include <cmath>
#include <cstdint>
#include <memory>
#include <mutex>
#include <unordered_map>

#include "libslic3r/AABBTreeIndirect.hpp"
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

// Split every edge whose XY length exceeds `max_len` at its midpoint, with an edge->midpoint map
// so neighbouring triangles split the same edge identically (no T-junctions: the mesh stays
// watertight). Vertical side-wall edges have zero XY length and are never split. Stops early
// when the next pass would exceed `max_tris`.
void subdivide_xy(indexed_triangle_set &its, float max_len, size_t max_tris) {
    const float max_len2 = max_len * max_len;
    auto key = [](int a, int b) -> uint64_t {
        if (a > b) std::swap(a, b);
        return (static_cast<uint64_t>(static_cast<uint32_t>(a)) << 32) | static_cast<uint32_t>(b);
    };
    auto xy_len2 = [&its](int a, int b) {
        const float dx = its.vertices[a].x() - its.vertices[b].x();
        const float dy = its.vertices[a].y() - its.vertices[b].y();
        return dx * dx + dy * dy;
    };
    for (int pass = 0; pass < 16; ++pass) {
        std::unordered_map<uint64_t, int> mid;
        for (const Slic3r::Vec3i32 &t : its.indices) {
            for (int e = 0; e < 3; ++e) {
                const int a = t[e];
                const int b = t[(e + 1) % 3];
                if (xy_len2(a, b) <= max_len2) continue;
                const uint64_t k = key(a, b);
                if (mid.count(k)) continue;
                mid.emplace(k, -1);
            }
        }
        if (mid.empty()) return;
        // Each split edge adds at most two triangles (one per side).
        if (its.indices.size() + mid.size() * 2 > max_tris) return;
        for (auto &[k, idx] : mid) {
            const int a = static_cast<int>(k >> 32);
            const int b = static_cast<int>(k & 0xffffffffu);
            idx = static_cast<int>(its.vertices.size());
            its.vertices.emplace_back((its.vertices[a] + its.vertices[b]) * 0.5f);
        }
        std::vector<Slic3r::Vec3i32> out;
        out.reserve(its.indices.size() * 2);
        for (const Slic3r::Vec3i32 &t : its.indices) {
            int v[3] = {t[0], t[1], t[2]};
            int m[3];
            int splits = 0;
            for (int e = 0; e < 3; ++e) {
                auto it = mid.find(key(v[e], v[(e + 1) % 3]));
                m[e] = it == mid.end() ? -1 : it->second;
                if (m[e] >= 0) ++splits;
            }
            if (splits == 0) {
                out.push_back(t);
                continue;
            }
            // Rotate so the pattern is canonical: 1 split -> edge 0 split; 2 splits -> edge 2 unsplit.
            int r = 0;
            if (splits == 1) {
                r = m[0] >= 0 ? 0 : (m[1] >= 0 ? 1 : 2);
            } else if (splits == 2) {
                const int unsplit = m[0] < 0 ? 0 : (m[1] < 0 ? 1 : 2);
                r = (unsplit + 1) % 3;
            }
            const int a = v[r], b = v[(r + 1) % 3], c = v[(r + 2) % 3];
            const int mab = m[r], mbc = m[(r + 1) % 3], mca = m[(r + 2) % 3];
            if (splits == 1) {
                out.emplace_back(a, mab, c);
                out.emplace_back(mab, b, c);
            } else if (splits == 2) {
                out.emplace_back(mab, b, mbc);
                out.emplace_back(a, mab, mbc);
                out.emplace_back(a, mbc, c);
            } else {
                out.emplace_back(a, mab, mca);
                out.emplace_back(mab, b, mbc);
                out.emplace_back(mca, mbc, c);
                out.emplace_back(mab, mbc, mca);
            }
        }
        its.indices = std::move(out);
    }
}

struct Probe {
    bool hit = false;
    float h = 0.0f;      // surface height under (x, y) in text-local Z
    float nz = 1.0f;     // surface normal Z component (1 = parallel to the text plane)
    float wall = -1.0f;  // solid thickness below the surface along -Z, or -1 if unknown
};

class SurfaceProber {
public:
    explicit SurfaceProber(const TextSurface &surface)
        : m_surface(surface),
          m_tree(Slic3r::AABBTreeIndirect::build_aabb_tree_over_indexed_triangle_set(
              surface.its().vertices, surface.its().indices)) {}

    Probe probe(float x, float y) {
        Probe p;
        const auto &its = m_surface.its();
        const float top = m_surface.reach_up() + 1.0f;
        // A tiny tilt keeps the slab test away from 0 * inf for perfectly axis-aligned rays;
        // at 100 mm it moves the hit by 1e-5 mm.
        const Slic3r::Vec3d origin(x, y, top);
        const Slic3r::Vec3d dir(1e-7, 1e-7, -1.0);
        if (!Slic3r::AABBTreeIndirect::intersect_ray_all_hits(its.vertices, its.indices, m_tree, origin, dir, m_hits)) {
            return p;
        }
        int best = -1;
        float best_abs = FLT_MAX;
        int fallback = -1;
        float fallback_abs = FLT_MAX;
        for (size_t i = 0; i < m_hits.size(); ++i) {
            const float z = top - m_hits[i].t;
            if (z > m_surface.reach_up() || z < -m_surface.reach_up()) continue;
            const float nz = normal_z(m_hits[i].id);
            const float az = std::abs(z);
            if (nz > 0.0f && az < best_abs) {
                best_abs = az;
                best = static_cast<int>(i);
            }
            if (az < fallback_abs) {
                fallback_abs = az;
                fallback = static_cast<int>(i);
            }
        }
        // Badly oriented meshes have no front-facing hit; take the nearest crossing anyway.
        if (best < 0) best = fallback;
        if (best < 0) return p;
        p.hit = true;
        p.h = top - m_hits[best].t;
        p.nz = std::abs(normal_z(m_hits[best].id));
        // Wall thickness: the next back-facing crossing below the entry point is where the ray
        // leaves the solid again.
        for (size_t i = static_cast<size_t>(best) + 1; i < m_hits.size(); ++i) {
            if (m_hits[i].t <= m_hits[best].t + 1e-4f) continue;
            if (normal_z(m_hits[i].id) < 0.0f) {
                p.wall = m_hits[i].t - m_hits[best].t;
                break;
            }
        }
        return p;
    }

private:
    float normal_z(int face) const {
        const auto &its = m_surface.its();
        const Slic3r::Vec3i32 &f = its.indices[face];
        const Slic3r::Vec3f n = (its.vertices[f[1]] - its.vertices[f[0]]).cross(its.vertices[f[2]] - its.vertices[f[0]]);
        const float len = n.norm();
        return len > 1e-12f ? n.z() / len : 0.0f;
    }

    const TextSurface &m_surface;
    Slic3r::AABBTreeIndirect::Tree3f m_tree;
    std::vector<igl::Hit<float>> m_hits;
};

} // namespace

void TextFitReport::to_array(float out[6]) const {
    out[0] = conformed ? 1.0f : 0.0f;
    out[1] = static_cast<float>(samples);
    out[2] = static_cast<float>(off_surface);
    out[3] = max_sag_mm;
    out[4] = min_normal_z;
    out[5] = min_wall_mm;
}

TextSurface::TextSurface(float min_x, float min_y, float max_x, float max_y, float reach_up, float reach_down)
    : m_min_x(min_x), m_min_y(min_y), m_max_x(max_x), m_max_y(max_y),
      m_reach_up(reach_up), m_reach_down(reach_down) {}

void TextSurface::add(const Slic3r::Vec3d &a, const Slic3r::Vec3d &b, const Slic3r::Vec3d &c, bool flip) {
    const double mnx = std::min({a.x(), b.x(), c.x()});
    const double mxx = std::max({a.x(), b.x(), c.x()});
    const double mny = std::min({a.y(), b.y(), c.y()});
    const double mxy = std::max({a.y(), b.y(), c.y()});
    const double mnz = std::min({a.z(), b.z(), c.z()});
    const double mxz = std::max({a.z(), b.z(), c.z()});
    if (mxx < m_min_x || mnx > m_max_x || mxy < m_min_y || mny > m_max_y) return;
    if (mxz < -m_reach_down || mnz > m_reach_up) return;
    if (!a.allFinite() || !b.allFinite() || !c.allFinite()) return;
    const int base = static_cast<int>(m_its.vertices.size());
    m_its.vertices.emplace_back(a.cast<float>());
    m_its.vertices.emplace_back(b.cast<float>());
    m_its.vertices.emplace_back(c.cast<float>());
    if (flip) {
        m_its.indices.emplace_back(base, base + 2, base + 1);
    } else {
        m_its.indices.emplace_back(base, base + 1, base + 2);
    }
}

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

TextSurface make_text_surface(const indexed_triangle_set &text_its, float depth_mm) {
    float mn[2] = {FLT_MAX, FLT_MAX};
    float mx[2] = {-FLT_MAX, -FLT_MAX};
    for (const Slic3r::Vec3f &v : text_its.vertices) {
        mn[0] = std::min(mn[0], v.x());
        mn[1] = std::min(mn[1], v.y());
        mx[0] = std::max(mx[0], v.x());
        mx[1] = std::max(mx[1], v.y());
    }
    if (text_its.vertices.empty()) {
        mn[0] = mn[1] = mx[0] = mx[1] = 0.0f;
    }
    // A surface can fall away from (or rise toward) the text plane by at most about half the
    // text's longest side before the text no longer fits; the downward reach adds room to find
    // where the ray leaves the wall again, for the wall-thickness check.
    const float half = 0.5f * std::max(mx[0] - mn[0], mx[1] - mn[1]);
    const float reach_up = half + std::max(depth_mm, 1.0f) + 1.0f;
    const float reach_down = reach_up + std::max(depth_mm, 1.0f) + 3.0f;
    const float margin = 0.5f;
    return TextSurface(mn[0] - margin, mn[1] - margin, mx[0] + margin, mx[1] + margin, reach_up, reach_down);
}

bool conform_text_mesh(indexed_triangle_set &text_its,
                       const TextSurface &surface,
                       float size_mm,
                       TextFitReport &report) {
    report = TextFitReport();
    if (text_its.vertices.empty()) return false;
    if (surface.empty()) {
        report.samples = static_cast<int>(text_its.vertices.size());
        report.off_surface = report.samples;
        return false;
    }

    SurfaceProber prober(surface);
    auto probe_all = [&prober](const indexed_triangle_set &its, std::vector<Probe> &out) {
        out.resize(its.vertices.size());
        for (size_t i = 0; i < its.vertices.size(); ++i) {
            out[i] = prober.probe(its.vertices[i].x(), its.vertices[i].y());
        }
    };

    std::vector<Probe> probes;
    probe_all(text_its, probes);

    bool planar = true;
    for (const Probe &p : probes) {
        if (!p.hit || std::abs(p.h) > 0.02f || p.nz < 0.999f) {
            planar = false;
            break;
        }
    }
    if (!planar) {
        // Fine enough that the chord between samples stays within a few microns of a curve the
        // size of the text, coarse enough to stay well under the triangle budget.
        const float s = std::clamp(std::isfinite(size_mm) ? size_mm * 0.05f : 0.5f, 0.35f, 2.0f);
        subdivide_xy(text_its, s, 150000);
        probe_all(text_its, probes);
    }

    float min_h = FLT_MAX;
    int found = 0;
    for (const Probe &p : probes) {
        report.samples++;
        if (!p.hit) {
            report.off_surface++;
            continue;
        }
        ++found;
        min_h = std::min(min_h, p.h);
        report.max_sag_mm = std::max(report.max_sag_mm, std::abs(p.h));
        report.min_normal_z = std::min(report.min_normal_z, p.nz);
        // Thickness along the text normal only means "wall behind the engraving" where the
        // surface roughly faces the text; where a curve falls away (a cylinder's flank) the ray
        // grazes it and cuts a short chord through solid material instead.
        if (p.wall >= 0.0f && p.nz > 0.7f) {
            report.min_wall_mm = report.min_wall_mm < 0.0f ? p.wall : std::min(report.min_wall_mm, p.wall);
        }
    }
    if (found == 0) return false;

    // Vertices past the edge of the face have nothing under them; drop them to the lowest
    // surface found so raised text stays anchored rather than shooting up (the fit report
    // flags them either way).
    const float fill = min_h;
    for (size_t i = 0; i < text_its.vertices.size(); ++i) {
        text_its.vertices[i].z() += probes[i].hit ? probes[i].h : fill;
    }
    report.conformed = !planar;
    return true;
}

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
                               std::string &err) {
    positions.clear();
    normals.clear();
    indices.clear();
    report = TextFitReport();

    const float d = std::clamp(std::isfinite(depth_mm) ? depth_mm : 1.0f, 0.2f, 20.0f);
    const float z_min = engrave ? -d : -kTextSurfaceOverlapMm;
    const float z_max = engrave ? kTextPreviewEngraveLiftMm : d;

    indexed_triangle_set its;
    if (!build_text_mesh(text, font_path, size_mm, z_min, z_max, its, err)) {
        return false;
    }

    if (surface_positions && surface_indices && raw_to_local) {
        Slic3r::Transform3d m = Slic3r::Transform3d::Identity();
        for (int c = 0; c < 4; ++c)
            for (int r = 0; r < 4; ++r) m.matrix()(r, c) = raw_to_local[c * 4 + r];
        const bool flip = m.linear().determinant() < 0.0;
        TextSurface surface = make_text_surface(its, d);
        const std::vector<float> &pos = *surface_positions;
        const std::vector<int> &idx = *surface_indices;
        const size_t end = std::min(index_end, idx.size());
        const size_t vcount = pos.size() / 3;
        auto vertex = [&](int i) {
            return m * Slic3r::Vec3d(pos[3 * i], pos[3 * i + 1], pos[3 * i + 2]);
        };
        for (size_t i = index_begin; i + 3 <= end; i += 3) {
            const int a = idx[i], b = idx[i + 1], c = idx[i + 2];
            if (a < 0 || b < 0 || c < 0) continue;
            if (static_cast<size_t>(a) >= vcount || static_cast<size_t>(b) >= vcount ||
                static_cast<size_t>(c) >= vcount) continue;
            surface.add(vertex(a), vertex(b), vertex(c), flip);
        }
        conform_text_mesh(its, surface, size_mm, report);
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
