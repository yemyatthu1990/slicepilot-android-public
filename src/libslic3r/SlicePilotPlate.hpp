#ifndef slic3r_SlicePilotPlate_hpp_
#define slic3r_SlicePilotPlate_hpp_

// SlicePilot: a build plate put together from several model files, shared by the Android JNI and iOS engine wrappers.

#include <algorithm>
#include <cmath>
#include <set>
#include <string>
#include <vector>

#include "Model.hpp"
#include "Print.hpp"
#include "PrintConfig.hpp"
#include "TriangleSelector.hpp"

namespace Slic3r {

// A model file on the plate. The first one also brings its print settings, the others only their parts.
struct SlicePilotPlateFile {
    std::string path;
    // The print's filament for each filament the file lists, both counted from 0: every file has a list of its own, so
    // "filament 2" can be another one in each of them. Empty when the file is alone and its numbers are the print's.
    std::vector<int> filaments;
};

// Objects switched off in the project (printable="0") are no parts of the plate in the apps, see preview_parse.cpp.
// With all of them off the apps show the whole file, so all of it is printed.
inline void slicepilot_drop_switched_off(Model &model)
{
    bool any = false;
    for (const ModelObject *object : model.objects)
        for (const ModelInstance *instance : object->instances) any = any || instance->printable;
    for (size_t i = model.objects.size(); i-- > 0;) {
        ModelObject *object = model.objects[i];
        bool dropped = false;
        for (size_t k = object->instances.size(); k-- > 0;) {
            if (object->instances[k]->printable) continue;
            if (any) {
                object->delete_instance(k);
                dropped = true;
            } else
                object->instances[k]->printable = true;
        }
        if (dropped && object->instances.empty()) model.delete_object(i);
    }
}

// What an object, a part or a height range picks a filament with, by its number. 0 means the object's own.
inline const std::vector<std::string> &slicepilot_filament_keys()
{
    static const std::vector<std::string> keys = {
        "extruder",
        "support_filament",
        "support_interface_filament",
        "outer_wall_filament_id",
        "inner_wall_filament_id",
        "sparse_infill_filament_id",
        "internal_solid_filament_id",
        "top_surface_filament_id",
        "bottom_surface_filament_id",
    };
    return keys;
}

// Turns the filament numbers in a file into the print's. A number the file does not list means its first filament,
// which is what it gets when the file is sliced on its own.
inline void slicepilot_renumber_filaments(Model &model, const std::vector<int> &filaments)
{
    if (filaments.empty())
        return;
    auto renumbered = [&filaments](int number) {
        const int to = number <= int(filaments.size()) ? filaments[number - 1] : filaments.front();
        return std::clamp(to + 1, 1, int(EnforcerBlockerType::ExtruderMax));
    };
    auto renumber = [&renumbered](ModelConfig &config) {
        for (const std::string &key : slicepilot_filament_keys())
            if (const auto *number = config.get().option<ConfigOptionInt>(key); number != nullptr && number->value > 0)
                config.set_key_value(key, new ConfigOptionInt(renumbered(number->value)));
    };
    EnforcerBlockerStateMap painted;
    painted[0] = EnforcerBlockerType::NONE;
    for (size_t state = 1; state < painted.size(); ++state)
        painted[state] = EnforcerBlockerType(renumbered(int(state)));

    for (ModelObject *object : model.objects) {
        if (!object->config.has("extruder") || object->config.extruder() <= 0)
            object->config.set_key_value("extruder", new ConfigOptionInt(1));
        renumber(object->config);
        for (auto &range : object->layer_config_ranges)
            renumber(range.second);
        for (ModelVolume *volume : object->volumes) {
            renumber(volume->config);
            const std::vector<bool> &used = volume->mmu_segmentation_facets.get_data().used_states;
            bool changes = false;
            for (size_t state = 1; state < std::min(used.size(), painted.size()); ++state)
                changes |= used[state] && painted[state] != EnforcerBlockerType(state);
            if (changes)
                volume->mmu_segmentation_facets.remap_states(*volume, painted);
        }
    }
}

// Prints all of an object in one of the print's filaments, counted from 1, whatever the file says about its parts, its
// paint and its height ranges.
inline void slicepilot_use_filament(ModelObject &object, int filament)
{
    auto forget = [](ModelConfig &config) {
        for (const std::string &key : slicepilot_filament_keys())
            config.erase(key);
    };
    forget(object.config);
    object.config.set_key_value("extruder", new ConfigOptionInt(filament));
    for (auto &range : object.layer_config_ranges)
        forget(range.second);
    for (ModelVolume *volume : object.volumes) {
        forget(volume->config);
        volume->mmu_segmentation_facets.reset();
    }
}

// Everything in the print's first filament: the colours are switched off.
inline void slicepilot_use_first_filament(Model &model)
{
    for (ModelObject *object : model.objects)
        slicepilot_use_filament(*object, 1);
}

// Print settings that only make sense with the nozzle size they were chosen for.
inline const std::set<std::string> &slicepilot_nozzle_keys()
{
    static const std::set<std::string> keys = {
        "layer_height",
        "initial_layer_print_height",
        "initial_layer_height",
        "line_width",
        "initial_layer_line_width",
        "inner_wall_line_width",
        "outer_wall_line_width",
        "sparse_infill_line_width",
        "internal_solid_infill_line_width",
        "skin_infill_line_width",
        "skeleton_infill_line_width",
        "top_surface_line_width",
        "support_line_width",
        "bridge_line_width",
        "infill_combination_max_layer_height",
    };
    return keys;
}

// The nozzle a file was prepared for, and its largest layer height. 0 when the file does not say.
struct SlicePilotFileNozzle {
    double diameter     = 0.0;
    double layer_height = 0.0;

    bool differs_from(double nozzle) const
    {
        return diameter > 0.0 ? std::abs(diameter - nozzle) > 0.05 : layer_height > nozzle * 0.80;
    }
};

inline SlicePilotFileNozzle slicepilot_file_nozzle(const DynamicPrintConfig &embedded)
{
    SlicePilotFileNozzle res;
    if (const auto *nozzles = embedded.option<ConfigOptionFloats>("nozzle_diameter"))
        for (double diameter : nozzles->values)
            if (std::isfinite(diameter) && diameter > 0.05)
                res.diameter = res.diameter == 0.0 ? diameter : std::min(res.diameter, diameter);
    for (const char *key : {"layer_height", "initial_layer_print_height", "initial_layer_height"})
        if (const auto *height = embedded.option<ConfigOptionFloat>(key); height != nullptr && std::isfinite(height->value))
            res.layer_height = std::max(res.layer_height, height->value);
    return res;
}

// Takes the settings for another nozzle off the objects of a file. Returns how many there were.
inline int slicepilot_forget_nozzle_settings(Model &model)
{
    int count = 0;
    for (ModelObject *object : model.objects)
        for (const std::string &key : slicepilot_nozzle_keys())
            count += object->config.erase(key);
    return count;
}

// Settings that were fine for the objects a file holds, but not for what is on the plate now. Nothing in the app shows
// them, so instead of refusing to slice, change them. To be called after Print::apply(); returns true when the print has
// to be applied again.
inline bool slicepilot_settle_plate(const Print &print, Model &model, DynamicPrintConfig &config)
{
    bool changed = false;
    if (print.config().print_sequence == PrintSequence::ByObject) {
        const bool several = print.num_object_instances() > 1;
        // A single object with a prime tower gets printed by layer anyway, but the engine then plans the order of the
        // materials as for printing by object. With a raft that isn't the order the tower was made for, and it gives up.
        const bool has_tower = print.objects().size() == 1 && print.extruders().size() > 1 && print.has_wipe_tower();
        // One object after the other only works while the toolhead gets around the finished ones.
        if (has_tower || (several && !Print::sequential_print_clearance_valid(print).string.empty())) {
            config.set_key_value("print_sequence", new ConfigOptionEnum<PrintSequence>(PrintSequence::ByLayer));
            changed = true;
        } else if (several) {
            // Both of these need a tower that grows with every layer.
            if (print.config().timelapse_type == TimelapseType::tlSmooth) {
                config.set_key_value("timelapse_type", new ConfigOptionEnum<TimelapseType>(TimelapseType::tlTraditional));
                changed = true;
            }
            if (print.config().enable_wrapping_detection) {
                config.set_key_value("enable_wrapping_detection", new ConfigOptionBool(false));
                changed = true;
            }
        }
    }
    // A prime tower grows along with every object, so they need the same layers.
    if (print.has_wipe_tower() && !print.validate_wipe_tower_layering().string.empty()) {
        const auto *height = config.option<ConfigOptionFloat>("layer_height");
        for (ModelObject *object : model.objects) {
            object->layer_height_profile.clear();
            for (const char *key : {"layer_height", "initial_layer_print_height", "raft_layers"})
                object->config.erase(key);
            for (auto &range : object->layer_config_ranges)
                if (height != nullptr && range.second.has("layer_height"))
                    range.second.set_key_value("layer_height", height->clone());
        }
        changed = true;
    }
    return changed;
}

} // namespace Slic3r

#endif
