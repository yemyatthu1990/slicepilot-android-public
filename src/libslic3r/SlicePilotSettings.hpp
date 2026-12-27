#ifndef slic3r_SlicePilotSettings_hpp_
#define slic3r_SlicePilotSettings_hpp_

// SlicePilot: print settings the slicer can work with, shared by the Android JNI and iOS engine wrappers.
//
// Settings come from the presets, a project file and the app. Desktop Orca checks them before it slices and asks the user
// to change what doesn't fit. The apps show few of them, so what doesn't fit is changed here: without that the slicer
// refuses, never ends or runs out of memory.

#include <algorithm>
#include <cmath>
#include <functional>
#include <mutex>
#include <set>
#include <string>
#include <utility>
#include <vector>

#include <boost/filesystem.hpp>

#include "BoundingBox.hpp"
#include "Flow.hpp"
#include "Model.hpp"
#include "Preset.hpp"
#include "PrintConfig.hpp"
#include "SlicePilotPlate.hpp"
#include "Utils.hpp"

namespace Slic3r {

// The 3MF reader unpacks every project into a folder of its own (Model::get_backup_path) and leaves it there, so the app's
// storage grew with each project. For the start of the app, when nothing is open yet.
inline void slicepilot_clear_unpacked_projects()
{
    static std::once_flag once;
    std::call_once(once, [] {
        boost::system::error_code ignored;
        boost::filesystem::remove_all(temporary_dir() + "/elegooslicer_model", ignored);
    });
}

// Selects a preset the bundle knows, also under a former name. select_preset_by_name() alone answers "true" for an unknown
// name too and takes the first preset of the list: the print would be sliced for another printer or material.
inline bool slicepilot_select(PresetCollection &presets, const std::string &name)
{
    const Preset *preset = name.empty() ? nullptr : presets.find_preset(name);
    if (preset == nullptr || !preset->is_visible)
        return false;
    const std::string known = preset->name;
    return presets.select_preset_by_name(known, true);
}

inline std::string slicepilot_unknown_preset(const std::string &name)
{
    return "The app has no profile called \"" + name + "\". Pick the printer, the material and the quality again.";
}

// The printer's smallest nozzle.
inline double slicepilot_min_nozzle(const DynamicPrintConfig &config)
{
    double res = 0.;
    if (const auto *nozzles = config.option<ConfigOptionFloats>("nozzle_diameter"))
        for (double diameter : nozzles->values)
            if (std::isfinite(diameter) && diameter > 0.05)
                res = res == 0. ? diameter : std::min(res, diameter);
    return res == 0. ? 0.4 : res;
}

// Whether desktop Orca would slice with this value.
inline bool slicepilot_usable(const std::string &key, const ConfigOption &option)
{
    static const std::set<std::string> above_zero = {"layer_height", "initial_layer_print_height", "bridge_flow", "internal_bridge_flow"};
    const ConfigOptionDef *def = print_config_def.get(key);
    if (def == nullptr)
        return true;
    auto fits = [def, &key](double value) {
        return std::isfinite(value) && def->is_value_valid(value) && (value > 0. || above_zero.count(key) == 0);
    };
    auto all_fit = [&fits](const auto &list, const auto &number) {
        for (size_t i = 0; i < list.values.size(); ++i)
            if (!list.is_nil(i) && !fits(number(list.values[i])))
                return false;
        // The slicer takes the first value where one is missing, so there has to be one.
        return !list.values.empty();
    };
    switch (option.type()) {
    case coFloat:
    case coPercent:
    case coFloatOrPercent:
        return fits(static_cast<const ConfigOptionFloat &>(option).value);
    case coInt:
        return fits(static_cast<const ConfigOptionInt &>(option).value);
    case coFloats:
    case coPercents:
        return all_fit(static_cast<const ConfigOptionVector<double> &>(option), [](double value) { return value; });
    case coInts:
        return all_fit(static_cast<const ConfigOptionVector<int> &>(option), [](int value) { return double(value); });
    case coFloatsOrPercents:
        return all_fit(static_cast<const ConfigOptionVector<FloatOrPercent> &>(option), [](const FloatOrPercent &value) { return value.value; });
    case coBools:
    case coEnums:
        return !static_cast<const ConfigOptionVectorBase &>(option).empty();
    default:
        return true;
    }
}

// What a project file changed, for the log.
struct SlicePilotFileSettings {
    SlicePilotFileNozzle nozzle;
    int applied      = 0;
    int unusable     = 0;
    int other_nozzle = 0; // layer heights and line widths for another nozzle, of the print and of its objects
};

// Puts the print settings of a project file over the presets. The printer, the spools and the place of the prime tower are
// the app's, and without colours so is which filament prints what.
inline SlicePilotFileSettings slicepilot_apply_file_settings(DynamicPrintConfig &config, const DynamicPrintConfig &embedded,
                                                             Model &model, bool multi_colour)
{
    static const std::set<std::string> app_keys = {
        "support_filament",     "support_interface_filament", "filament_type", "filament_colour", "filament_multi_colour",
        "filament_ids",         "filament_settings_id",       "filament_map",  "wipe_tower_x",    "wipe_tower_y",
        "wipe_tower_rotation_angle",
    };
    static const std::set<std::string> colour_keys = {
        "outer_wall_filament_id",     "inner_wall_filament_id",  "sparse_infill_filament_id",  "internal_solid_filament_id",
        "top_surface_filament_id",    "bottom_surface_filament_id", "wipe_tower_filament",
    };
    SlicePilotFileSettings res;
    if (embedded.empty())
        return res;
    res.nozzle = slicepilot_file_nozzle(embedded);
    const bool other_nozzle = res.nozzle.differs_from(slicepilot_min_nozzle(config));
    for (const std::string &key : Preset::print_options()) {
        const ConfigOption *option = embedded.option(key);
        if (option == nullptr || app_keys.count(key) > 0 || (!multi_colour && colour_keys.count(key) > 0))
            continue;
        if (other_nozzle && slicepilot_nozzle_keys().count(key) > 0)
            ++res.other_nozzle;
        else if (!slicepilot_usable(key, *option))
            ++res.unusable;
        else {
            config.set_key_value(key, option->clone());
            ++res.applied;
        }
    }
    if (other_nozzle)
        res.other_nozzle += slicepilot_forget_nozzle_settings(model);
    return res;
}

// The settings the app asks for, over those of the presets in config. It takes some of them out of project files, so they are
// checked like those. The ones to leave out go to unusable, for the log.
inline DynamicPrintConfig slicepilot_app_settings(const std::string &ini, const DynamicPrintConfig &config, std::string &unusable)
{
    DynamicPrintConfig asked;
    asked.load_from_ini_string(ini, ForwardCompatibilitySubstitutionRule::EnableSilent);
    for (const std::string &key : asked.keys())
        if (const ConfigOption *option = asked.option(key); !slicepilot_usable(key, *option)) {
            unusable += (unusable.empty() ? "" : ", ") + key + " " + option->serialize();
            asked.erase(key);
        }
    // Every print in colours asks for several filaments in one nozzle. A printer with several nozzles knows better: one that
    // changes tools would pull the filament out of the nozzle, and heat the tool it puts away instead of the next one.
    if (const auto *nozzles = config.option<ConfigOptionFloats>("nozzle_diameter"); nozzles != nullptr && nozzles->values.size() > 1)
        asked.erase("single_extruder_multi_material");
    return asked;
}

// Changes the settings the slicer can't work with, of the print and of single objects, parts and height ranges. To be
// called once all settings are in. Returns the changes for the log.
inline std::vector<std::string> slicepilot_fit_settings(DynamicPrintConfig &config, Model &model)
{
    struct Settings {
        const DynamicPrintConfig                                &values;
        std::function<void(const std::string &, ConfigOption *)> set;
        const char                                              *of;
    };
    std::vector<Settings> all;
    all.push_back({config, [&config](const std::string &key, ConfigOption *value) { config.set_key_value(key, value); }, ""});
    auto add = [&all](ModelConfig &values, const char *of) {
        all.push_back({values.get(), [&values](const std::string &key, ConfigOption *value) { values.set_key_value(key, value); }, of});
    };
    std::vector<std::string> changes;
    auto note = [&changes](const std::string &what, const ConfigOption *from, const ConfigOption *to) {
        changes.push_back(what + " " + (from ? from->serialize() : "none") + " -> " + (to ? to->serialize() : "the print's"));
    };
    auto change = [&note](const Settings &settings, const std::string &key, ConfigOption *to) {
        note(settings.of + key, settings.values.option(key), to);
        settings.set(key, to);
    };

    // Values out of a file. The print's own are checked when they are taken from it.
    const ConfigOption *print_height = config.option("layer_height");
    auto check = [&](ModelConfig &values, const char *of) {
        for (const std::string &key : values.keys())
            if (const ConfigOption *option = values.option(key); !slicepilot_usable(key, *option)) {
                // A height range has to have a layer height.
                ConfigOption *to = key == "layer_height" && print_height != nullptr ? print_height->clone() : nullptr;
                note(of + key, option, to);
                if (to != nullptr)
                    values.set_key_value(key, to);
                else
                    values.erase(key);
            }
        add(values, of);
    };
    for (ModelObject *object : model.objects) {
        check(object->config, "object ");
        for (auto &range : object->layer_config_ranges)
            check(range.second, "height range ");
        for (ModelVolume *volume : object->volumes)
            check(volume->config, "part ");
    }

    // Layers a nozzle can press onto the one below.
    constexpr double min_height = 0.02;
    const double     nozzle     = slicepilot_min_nozzle(config);
    const double     max_height = 0.8 * nozzle;
    double           tallest    = 0.;
    for (const Settings &settings : all)
        if (const auto *height = settings.values.option<ConfigOptionFloat>("layer_height")) {
            const double fits = std::clamp(height->value, min_height, max_height);
            if (std::abs(fits - height->value) > EPSILON)
                change(settings, "layer_height", new ConfigOptionFloat(fits));
            tallest = std::max(tallest, fits);
        }
    // The layers drawn by hand or made adaptive on the desktop: pairs of a z and the height there.
    for (ModelObject *object : model.objects) {
        std::vector<coordf_t> profile = object->layer_height_profile.get();
        if (!std::all_of(profile.begin(), profile.end(), [](coordf_t value) { return std::isfinite(value); }))
            profile.clear();
        for (size_t i = 1; i < profile.size(); i += 2) {
            profile[i] = std::clamp(profile[i], min_height, max_height);
            tallest    = std::max(tallest, profile[i]);
        }
        object->layer_height_profile.set(std::move(profile));
    }
    // Some presets begin with a layer as high as the nozzle is wide, which works with their wider lines.
    double first = tallest;
    if (const auto *height = config.option<ConfigOptionFloat>("initial_layer_print_height")) {
        first = height->value >= min_height && height->value <= nozzle + EPSILON ? height->value : std::clamp(height->value, min_height, max_height);
        if (first != height->value)
            change(all.front(), "initial_layer_print_height", new ConfigOptionFloat(first));
    }

    // Lines are wider than high. 0 leaves the width to the slicer.
    auto fit_width = [&change, nozzle](const Settings &settings, const std::string &key, double height) {
        const auto *width = settings.values.option<ConfigOptionFloatOrPercent>(key);
        if (width == nullptr || width->value <= 0.)
            return;
        const double mm = width->get_abs_value(nozzle);
        if (mm < std::max(0.5 * nozzle, 1.05 * height) || mm > MAX_LINE_WIDTH_MULTIPLIER * nozzle)
            change(settings, key, new ConfigOptionFloatOrPercent(std::max(1.05 * nozzle, 1.25 * height), false));
    };
    const auto *first_width     = config.option<ConfigOptionFloatOrPercent>("initial_layer_line_width");
    const bool  own_first_width = first_width != nullptr && first_width->value > 0.;
    if (own_first_width)
        fit_width(all.front(), "initial_layer_line_width", first);
    for (const Settings &settings : all) {
        for (const char *key : {"line_width", "inner_wall_line_width", "outer_wall_line_width", "sparse_infill_line_width",
                                "internal_solid_infill_line_width", "skin_infill_line_width", "skeleton_infill_line_width",
                                "top_surface_line_width", "support_line_width"})
            fit_width(settings, key, own_first_width ? tallest : std::max(tallest, first));
        // A bridge is a round thread through the air, no thicker than the nozzle.
        if (const auto *width = settings.values.option<ConfigOptionFloatOrPercent>("bridge_line_width"); width != nullptr && width->value > 0.) {
            const double mm = width->get_abs_value(nozzle);
            if (mm < std::max(0.5 * nozzle, tallest) || mm > nozzle + EPSILON)
                change(settings, "bridge_line_width", new ConfigOptionFloatOrPercent(100., true));
        }
    }

    // Infill of several layers at once is as high as all of them. Solid infill then needs lines wider than that.
    auto own_or_print = [&config](const Settings &settings, const std::string &key) {
        const ConfigOption *own = settings.values.option(key);
        return own != nullptr ? own : config.option(key);
    };
    for (const Settings &settings : all) {
        const auto *combine = dynamic_cast<const ConfigOptionBool *>(own_or_print(settings, "infill_combination"));
        const auto *density = dynamic_cast<const ConfigOptionFloat *>(own_or_print(settings, "sparse_infill_density"));
        if (combine == nullptr || !combine->value || density == nullptr || density->value < 100. - EPSILON)
            continue;
        double narrowest = 1.125 * nozzle;
        for (const char *key : {"sparse_infill_line_width", "internal_solid_infill_line_width"}) {
            const auto *width = dynamic_cast<const ConfigOptionFloatOrPercent *>(own_or_print(settings, key));
            if (width != nullptr && width->value <= 0.)
                width = dynamic_cast<const ConfigOptionFloatOrPercent *>(own_or_print(settings, "line_width"));
            if (width != nullptr && width->value > 0.)
                narrowest = std::min(narrowest, width->get_abs_value(nozzle));
        }
        const auto  *limit = dynamic_cast<const ConfigOptionFloatOrPercent *>(own_or_print(settings, "infill_combination_max_layer_height"));
        const double most  = limit != nullptr && limit->value > 0. ? std::min(nozzle, limit->get_abs_value(nozzle)) : nozzle;
        if (most > narrowest / 1.05)
            change(settings, "infill_combination_max_layer_height", new ConfigOptionFloatOrPercent(narrowest / 1.05, false));
    }

    // A tower so narrow that nothing can be wiped in it.
    if (const auto *width = config.option<ConfigOptionFloat>("prime_tower_width"))
        if (const double fits = std::max(10., 15. * nozzle); width->value < fits)
            change(all.front(), "prime_tower_width", new ConfigOptionFloat(fits));

    // Beams between two materials: the finer and the deeper, the more memory they take.
    for (const Settings &settings : all) {
        if (const auto *beam = settings.values.option<ConfigOptionFloat>("interlocking_beam_width"))
            if (const double fits = std::min(nozzle, 0.4); beam->value < fits)
                change(settings, "interlocking_beam_width", new ConfigOptionFloat(fits));
        for (const char *key : {"interlocking_depth", "interlocking_boundary_avoidance"})
            if (const auto *cells = settings.values.option<ConfigOptionInt>(key); cells != nullptr && cells->value > 10)
                change(settings, key, new ConfigOptionInt(10));
    }
    return changes;
}

// The plate to print on. The app asks for a textured or a smooth one, as far as the printer has a choice: without it Orca
// uses the printer's own plate, and filaments only have temperatures for that. Returns the changes for the log.
inline std::vector<std::string> slicepilot_settle_bed(DynamicPrintConfig &config, bool is_bbl_printer)
{
    std::vector<std::string> changes;
    BedType own = btPEI;
    if (const auto *name = config.option<ConfigOptionString>("default_bed_type"); name != nullptr && !name->value.empty()) {
        BedType named = btDefault;
        if (!ConfigOptionEnum<BedType>::from_string(name->value, named))
            named = BedType(std::atoi(name->value.c_str())); // how older profiles wrote it
        if (named > btDefault && named < btCount)
            own = named;
    }
    const auto *chosen = config.option<ConfigOptionEnum<BedType>>("curr_bed_type");
    BedType     plate  = chosen != nullptr ? chosen->value : btDefault;
    const auto *choice = config.option<ConfigOptionBool>("support_multi_bed_types");
    if (plate <= btDefault || plate >= btCount || (!is_bbl_printer && (choice == nullptr || !choice->value))) {
        if (plate != own)
            changes.push_back("plate " + get_bed_temp_key(plate) + " -> " + get_bed_temp_key(own));
        plate = own;
        config.set_key_value("curr_bed_type", new ConfigOptionEnum<BedType>(own));
    }

    // 0 says a filament isn't made for the plate. The user can also switch the bed off, which sets it for all of these.
    auto *later = config.option<ConfigOptionInts>(get_bed_temp_key(plate), true);
    auto *start = config.option<ConfigOptionInts>(get_bed_temp_1st_layer_key(plate), true);
    for (BedType other : {own, btPEI, btPTE}) {
        const auto *other_later = config.option<ConfigOptionInts>(get_bed_temp_key(other));
        const auto *other_start = config.option<ConfigOptionInts>(get_bed_temp_1st_layer_key(other));
        if (other == plate || other_later == nullptr || other_later->values.empty() || other_start == nullptr || other_start->values.empty())
            continue;
        const size_t filaments = std::max({later->values.size(), start->values.size(), other_later->values.size(), other_start->values.size()});
        for (auto *temps : {later, start})
            temps->values.resize(filaments, temps->values.empty() ? 0 : temps->values.front());
        for (size_t i = 0; i < filaments; ++i)
            if (later->values[i] <= 0 && start->values[i] <= 0 && (other_later->get_at(i) > 0 || other_start->get_at(i) > 0)) {
                later->values[i] = other_later->get_at(i);
                start->values[i] = other_start->get_at(i);
                changes.push_back("bed for filament " + std::to_string(i + 1) + " 0 -> " + std::to_string(start->values[i]));
            }
    }
    return changes;
}

// Far bigger than the printer, or without a size. The app doesn't let it on the plate, and slicing it would take more
// memory than a phone has.
inline bool slicepilot_beyond_printer(const Model &model, const DynamicPrintConfig &config)
{
    BoundingBoxf plate;
    if (const auto *area = config.option<ConfigOptionPoints>("printable_area"))
        for (const Vec2d &point : area->values)
            plate.merge(point);
    const auto  *height = config.option<ConfigOptionFloat>("printable_height");
    const double wide   = plate.defined ? 2. * std::max(plate.size().x(), plate.size().y()) : 0.;
    const double tall   = height != nullptr ? 2. * height->value : 0.;
    for (const ModelObject *object : model.objects)
        for (size_t i = 0; i < object->instances.size(); ++i) {
            const BoundingBoxf3 box = object->instance_bounding_box(i);
            if (!box.defined)
                continue;
            const Vec3d size = box.size();
            if (!size.allFinite() || (wide > 0. && std::max(size.x(), size.y()) > wide) || (tall > 0. && size.z() > tall))
                return true;
        }
    return false;
}

} // namespace Slic3r

#endif
