// OrcaSlicer profiles brought in by the user: printer, filament and process presets out of `.json`
// files and out of the bundles OrcaSlicer exports (`.zip`, `.orca_printer`, `.orca_filament`,
// `.orca_bundle`, all zip archives). Shared by the Android (slice_jni.cpp) and iOS
// (slice_engine.cpp) engines; the caller holds the lock around the PresetBundle.
//
// libslic3r's own importer does the loading and saving, one preset at a time. It only logs why it
// leaves a preset out, though, so this works out the reason first, for the app to show.
#pragma once

#include <algorithm>
#include <array>
#include <map>
#include <set>
#include <string>
#include <vector>

#include <boost/algorithm/string.hpp>
#include <boost/filesystem.hpp>
#include <boost/nowide/fstream.hpp>
#include <nlohmann/json.hpp>

#include "AppConfig.hpp"
#include "PresetBundle.hpp"
#include "Semver.hpp"
#include "Utils.hpp"
#include "miniz_extension.hpp"

namespace preset_import {

using nlohmann::json;
using Slic3r::Preset;
using Slic3r::PresetBundle;
using Slic3r::PresetCollection;

struct Kind {
    const char *name;         // what the app calls it
    const char *settings_id;  // the key the engine tells the kinds apart by
    const char *vendor_type;  // "type" in the profiles OrcaSlicer ships, which have no settings id
    const char *cloud_type;   // "type" in the profiles of Orca Cloud
};
inline const std::array<Kind, 3> &kinds() {
    static const std::array<Kind, 3> all = {{
        {"printer", "printer_settings_id", "machine", "printer"},
        {"process", "print_settings_id", "process", "print"},
        {"filament", "filament_settings_id", "filament", "filament"},
    }};
    return all;
}

inline PresetCollection &collection(PresetBundle &bundle, size_t kind) {
    if (kind == 0) return bundle.printers;
    if (kind == 1) return bundle.prints;
    return bundle.filaments;
}

struct Candidate {
    size_t kind = 0;
    std::string name;
    json data;
};

inline std::string text(const json &j, const char *key) {
    const auto it = j.find(key);
    return it != j.end() && it->is_string() ? boost::trim_copy(it->get<std::string>()) : std::string();
}

inline bool is_zip(const std::string &bytes) { return boost::starts_with(bytes, "PK\x03\x04"); }

// A preset name becomes a file name.
inline bool is_safe_name(const std::string &name) {
    return !name.empty() && name.size() < 200 && name.find_first_of("/\\") == std::string::npos && name != "." && name != "..";
}

// Without emoji and other four-byte characters: Java's strings spell those differently from the engine's,
// so a preset with one in its name could be listed on Android but never picked.
inline std::string plain_name(const std::string &name) {
    std::string out;
    for (size_t i = 0; i < name.size(); ++i) {
        if (static_cast<unsigned char>(name[i]) >= 0xF0) i += 3;
        else out += name[i];
    }
    return boost::trim_copy(out);
}

struct Import {
    std::vector<Candidate> found;
    json imported = json::array();
    json skipped = json::array();

    void skip(const std::string &name, const char *reason, const std::string &detail = {}) {
        skipped.push_back({{"name", name}, {"reason", reason}, {"detail", detail}});
    }

    // `quiet`: an archive also holds manifests and pictures, which are nothing to complain about.
    void read_json(const std::string &file, const std::string &bytes, bool quiet) {
        json j = json::parse(bytes, nullptr, false);
        if (j.is_discarded() || !j.is_object()) {
            skip(file, "unreadable");
            return;
        }
        for (size_t kind = 0; kind < kinds().size(); ++kind) {
            const std::string type = text(j, "type");
            if (!j.contains(kinds()[kind].settings_id) && type != kinds()[kind].vendor_type && type != kinds()[kind].cloud_type) continue;
            const std::string name = plain_name(text(j, "name"));
            if (!is_safe_name(name)) break;
            j["name"] = name;
            // The names of others in here have to keep matching theirs.
            for (const char *key : {"inherits", "compatible_printers", "default_print_profile"}) {
                const auto ref = j.find(key);
                if (ref == j.end()) continue;
                if (ref->is_string()) *ref = plain_name(ref->get<std::string>());
                else if (ref->is_array())
                    for (json &item : *ref)
                        if (item.is_string()) item = plain_name(item.get<std::string>());
            }
            found.push_back({kind, name, std::move(j)});
            return;
        }
        if (!quiet) skip(file, "unsupported");
    }

    void read_zip(const std::string &file, const std::string &path) {
        constexpr mz_uint64 MAX_ENTRY = 16 * 1024 * 1024;
        constexpr mz_uint MAX_ENTRIES = 5000;
        mz_zip_archive zip;
        mz_zip_zero_struct(&zip);
        if (!Slic3r::open_zip_reader(&zip, path)) {
            skip(file, "unreadable");
            return;
        }
        const size_t before = found.size() + skipped.size();
        const mz_uint count = std::min(mz_zip_reader_get_num_files(&zip), MAX_ENTRIES);
        for (mz_uint i = 0; i < count; ++i) {
            mz_zip_archive_file_stat stat;
            if (!mz_zip_reader_file_stat(&zip, i, &stat) || stat.m_is_directory) continue;
            std::string name = stat.m_filename;
            name = name.substr(name.find_last_of("/\\") + 1);
            if (!boost::iends_with(name, ".json") || name == "bundle_structure.json") continue;
            // Macs put a "._x.json" next to every "x.json" they pack.
            if (boost::starts_with(name, "._")) continue;
            if (stat.m_uncomp_size > MAX_ENTRY) {
                skip(name, "unreadable");
                continue;
            }
            std::string bytes(size_t(stat.m_uncomp_size), '\0');
            if (bytes.empty() || !mz_zip_reader_extract_to_mem(&zip, i, bytes.data(), bytes.size(), 0)) {
                skip(name, "unreadable");
                continue;
            }
            read_json(name, bytes, true);
        }
        Slic3r::close_zip_reader(&zip);
        if (found.size() + skipped.size() == before) skip(file, "unsupported");
    }

    void read_file(const std::string &path) {
        const std::string file = boost::filesystem::path(path).filename().string();
        boost::nowide::ifstream in(path, std::ios::binary);
        const std::string bytes((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
        if (bytes.empty()) skip(file, "unreadable");
        else if (is_zip(bytes)) read_zip(file, path);
        else read_json(file, bytes, false);
    }

    // Lays a preset over the parents that came with it, so it does not depend on another import: what
    // is left in `inherits` is either empty or a profile the app has to have already.
    json resolved(const Candidate &c, PresetBundle &bundle) const {
        json out = c.data;
        std::set<std::string> seen = {c.name};
        for (std::string parent = text(out, "inherits"); !parent.empty(); parent = text(out, "inherits")) {
            const Preset *known = collection(bundle, c.kind).find_preset2(parent, true);
            if (known != nullptr && known->is_system) break;
            const Candidate *base = nullptr;
            for (const Candidate &other : found)
                if (other.kind == c.kind && other.name == parent) base = &other;
            if (base == nullptr || !seen.insert(parent).second) break;
            json merged = base->data;
            merged.erase("inherits");
            for (const auto &item : out.items())
                if (item.key() != "inherits") merged[item.key()] = item.value();
            if (base->data.contains("inherits")) merged["inherits"] = base->data["inherits"];
            out = std::move(merged);
        }
        return out;
    }

    void import(const Candidate &c, PresetBundle &bundle, Slic3r::AppConfig &app_config, const boost::filesystem::path &dir) {
        PresetCollection &presets = collection(bundle, c.kind);
        if (text(c.data, "instantiation") == "false") return;  // only there for others to build on
        if (const Preset *p = presets.find_preset(c.name, false); p != nullptr && (p->is_system || p->is_default)) {
            skip(c.name, "builtin");
            return;
        }
        json j = resolved(c, bundle);
        const std::string parent = text(j, "inherits");
        if (!parent.empty() && presets.find_preset2(parent, true) == nullptr) {
            skip(c.name, "missing_parent", parent);
            return;
        }
        const char *id = kinds()[c.kind].settings_id;
        if (!j.contains(id)) j[id] = c.kind == 2 ? json::array({c.name}) : json(c.name);
        if (!Slic3r::Semver::parse(text(j, "version"))) j["version"] = "1.0.0.0";

        const std::string file = (dir / "preset.json").string();
        {
            boost::nowide::ofstream out(file, std::ios::binary | std::ios::trunc);
            out << j.dump(4, ' ', false, json::error_handler_t::replace);
        }
        std::vector<std::string> files = {file};
        bundle.import_presets(files, [](const std::string &) { return 1; },
                              Slic3r::ForwardCompatibilitySubstitutionRule::EnableSilent, app_config);
        Preset *preset = presets.find_preset(c.name, false, true);
        if (files.empty() || preset == nullptr) {
            skip(c.name, "unreadable");
            return;
        }
        preset->is_visible = true;
        imported.push_back({{"type", kinds()[c.kind].name}, {"name", preset->name}});
    }
};

// Loads every preset in `paths`, replacing earlier imports of the same name, and answers
// {"imported":[{"type","name"}],"skipped":[{"name","reason","detail"}]}. Reasons: builtin,
// missing_parent (detail = the parent), unsupported, unreadable.
inline std::string run(PresetBundle &bundle, Slic3r::AppConfig &app_config, const std::vector<std::string> &paths) {
    namespace fs = boost::filesystem;
    Import work;
    for (const std::string &path : paths) work.read_file(path);

    const std::string printer = bundle.printers.get_selected_preset_name();
    const std::string process = bundle.prints.get_selected_preset_name();
    const std::string filament = bundle.filaments.get_selected_preset_name();
    const fs::path dir = fs::path(Slic3r::data_dir()) / "cache" / "preset_import";
    boost::system::error_code ec;
    fs::create_directories(dir, ec);
    for (size_t kind = 0; kind < kinds().size(); ++kind)
        for (const Candidate &c : work.found)
            if (c.kind == kind) {
                try {
                    work.import(c, bundle, app_config, dir);
                } catch (const std::exception &) {
                    work.skip(c.name, "unreadable");
                }
            }
    fs::remove_all(dir, ec);
    bundle.printers.select_preset_by_name(printer, true);
    bundle.prints.select_preset_by_name(process, true);
    bundle.filaments.select_preset_by_name(filament, true);
    bundle.update_compatible(Slic3r::PresetSelectCompatibleType::Never);
    return json({{"imported", work.imported}, {"skipped", work.skipped}})
        .dump(-1, ' ', true, json::error_handler_t::replace);
}

inline json machine(PresetBundle &bundle, const Preset &preset) {
    json out = {{"name", preset.name}, {"instantiation", "true"}};
    for (const char *key : {"printable_area", "printable_height", "nozzle_diameter", "single_extruder_multi_material",
                            "extruder_offset", "manual_filament_change", "machine_start_gcode", "change_filament_gcode",
                            "default_print_profile", "default_filament_profile"}) {
        const Slic3r::ConfigOption *opt = preset.config.option(key);
        if (opt == nullptr) continue;
        if (const auto *vec = dynamic_cast<const Slic3r::ConfigOptionVectorBase *>(opt)) out[key] = vec->vserialize();
        else if (const auto *str = dynamic_cast<const Slic3r::ConfigOptionString *>(opt)) out[key] = str->value;
        else out[key] = opt->serialize();
    }
    // The app leaves the filament loading of Bambu's machines alone, which it knows by this key.
    const Preset *parent = bundle.printers.find_preset2(preset.inherits(), true);
    if (parent != nullptr && parent->vendor != nullptr && parent->vendor->id == "BBL") out["include"] = json::array();
    return out;
}

// {"printer":[names],"process":[names],"filament":[names],"machines":[{...}]}: what was imported, and
// each printer's bed and tools in the form of a bundled machine profile.
inline std::string list(PresetBundle &bundle) {
    json out = json::object();
    for (size_t kind = 0; kind < kinds().size(); ++kind) {
        json names = json::array();
        for (const Preset &p : collection(bundle, kind))
            if (p.is_user()) names.push_back(p.name);
        out[kinds()[kind].name] = std::move(names);
    }
    json machines = json::array();
    for (const Preset &p : bundle.printers)
        if (p.is_user()) machines.push_back(machine(bundle, p));
    out["machines"] = std::move(machines);
    return out.dump(-1, ' ', true, json::error_handler_t::replace);
}

// The process presets for an imported printer that came without any and builds on no known one: those of
// OrcaSlicer's own generic printer with the closest nozzle. A JSON list, empty for every other printer.
inline std::string stand_in_processes(PresetBundle &bundle) {
    json names = json::array();
    const Preset &printer = bundle.printers.get_edited_preset();
    const auto *nozzles = printer.config.option<Slic3r::ConfigOptionFloats>("nozzle_diameter");
    if (printer.is_user() && nozzles != nullptr && !nozzles->values.empty()) {
        const double nozzle = nozzles->values.front();
        const auto *flavor = printer.config.option<Slic3r::ConfigOptionEnum<Slic3r::GCodeFlavor>>("gcode_flavor");
        const bool klipper = flavor != nullptr && flavor->value == Slic3r::gcfKlipper;
        std::string donor = "MyKlipper 0.4 nozzle";
        if (nozzle < 0.3) donor = "MyKlipper 0.2 nozzle";
        else if (nozzle >= 0.7) donor = "MyKlipper 0.8 nozzle";
        else if (nozzle >= 0.5) donor = "MyKlipper 0.6 nozzle";
        else if (!klipper) donor = "MyMarlin 0.4 nozzle";
        for (const Preset &p : bundle.prints) {
            if (!p.is_system || !p.is_visible) continue;
            const auto *printers = p.config.option<Slic3r::ConfigOptionStrings>("compatible_printers");
            if (printers != nullptr && std::find(printers->values.begin(), printers->values.end(), donor) != printers->values.end())
                names.push_back(p.name);
        }
    }
    return names.dump(-1, ' ', true, json::error_handler_t::replace);
}

inline bool remove(PresetBundle &bundle, const std::string &type, const std::string &name) {
    for (size_t kind = 0; kind < kinds().size(); ++kind) {
        if (type != kinds()[kind].name) continue;
        PresetCollection &presets = collection(bundle, kind);
        const Preset *preset = presets.find_preset(name, false, true);
        if (preset == nullptr || !preset->is_user()) return false;
        // Selections are positions in the list, which shifts.
        const std::string selected = presets.get_selected_preset_name();
        if (!presets.delete_preset(name)) return false;
        presets.select_preset_by_name(selected == name ? std::string() : selected, true);
        bundle.update_compatible(Slic3r::PresetSelectCompatibleType::Never);
        return true;
    }
    return false;
}

} // namespace preset_import
