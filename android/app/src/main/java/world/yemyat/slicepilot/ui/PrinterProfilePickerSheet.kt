package world.yemyat.slicepilot.ui

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.DeleteOutline
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import world.yemyat.slicepilot.R
import world.yemyat.slicepilot.model.ImportedProfiles
import world.yemyat.slicepilot.ui.theme.BrandSectionLabel
import world.yemyat.slicepilot.ui.theme.Radius
import world.yemyat.slicepilot.ui.theme.Space

/**
 * Field styled like [world.yemyat.slicepilot.ui.theme.DropdownRow] that opens a searchable
 * [PrinterProfilePickerSheet] so users can switch cleanly across all bundled multi-vendor
 * slicer profiles (Snapmaker, Bambu Lab, Creality, Prusa, FlashForge, Anycubic, Elegoo,
 * Voron, Qidi, Generic Klipper/Marlin) without lag or being locked to a single vendor.
 */
@Composable
fun PrinterProfileSelectorRow(
    vm: AppViewModel,
    label: String,
    selected: String?,
    recommended: List<String>,
    allProfiles: List<String>,
    enabled: Boolean = true,
    onSelect: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    var open by remember { mutableStateOf(false) }
    Column(
        modifier = modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(Space.xs),
    ) {
        BrandSectionLabel(label)
        Box(modifier = Modifier.fillMaxWidth()) {
            OutlinedTextField(
                value = selected ?: stringResource(R.string.ui_not_set),
                onValueChange = {},
                readOnly = true,
                enabled = enabled,
                maxLines = 2,
                trailingIcon = {
                    Icon(
                        imageVector = Icons.Filled.KeyboardArrowDown,
                        contentDescription = stringResource(R.string.ui_choose_named, label),
                    )
                },
                shape = RoundedCornerShape(Radius.md),
                modifier = Modifier.fillMaxWidth(),
            )
            if (enabled) {
                Box(
                    modifier =
                        Modifier
                            .matchParentSize()
                            .clickable { open = true },
                )
            }
        }
    }

    if (open) {
        PrinterProfilePickerSheet(
            vm = vm,
            selected = selected,
            recommended = recommended,
            allProfiles = allProfiles,
            onSelect = {
                onSelect(it)
                open = false
            },
            onDismiss = { open = false },
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PrinterProfilePickerSheet(
    vm: AppViewModel,
    selected: String?,
    recommended: List<String>,
    allProfiles: List<String>,
    onSelect: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    val scheme = MaterialTheme.colorScheme
    var query by remember { mutableStateOf("") }
    val trimmed = query.trim()

    val imported by vm.importedProfiles.collectAsStateWithLifecycle()
    val importing by vm.importingProfiles.collectAsStateWithLifecycle()
    val importResult by vm.profileImportResult.collectAsStateWithLifecycle()
    var confirmDelete by remember { mutableStateOf<ImportedProfiles.Item?>(null) }
    // OrcaSlicer's own file endings have no type a phone knows, so nothing can be filtered here.
    val filePicker =
        rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { vm.importProfiles(it) }
    val importedPrinters =
        remember(imported) {
            imported.items.filter { it.kind == ImportedProfiles.Kind.PRINTER }.map { it.name }.toSet()
        }
    val filteredImported =
        remember(imported, trimmed) { imported.items.filter { matchesQuery(it.name, trimmed) } }

    val recommendedSet = remember(recommended) { recommended.toSet() }
    val filteredRecommended =
        remember(recommended, importedPrinters, trimmed) {
            recommended.filter { it !in importedPrinters && matchesQuery(it, trimmed) }
        }
    val filteredOther =
        remember(allProfiles, recommendedSet, importedPrinters, trimmed) {
            allProfiles.filter { it !in recommendedSet && it !in importedPrinters && matchesQuery(it, trimmed) }
        }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        containerColor = scheme.surface,
    ) {
        Column(
            modifier =
                Modifier
                    .fillMaxWidth()
                    .navigationBarsPadding()
                    .padding(horizontal = 20.dp),
        ) {
            Text(
                stringResource(R.string.slicer_printer_profile),
                fontSize = 19.sp,
                fontWeight = FontWeight.Bold,
                color = scheme.onSurface,
            )
            Spacer(Modifier.height(4.dp))
            Text(
                stringResource(R.string.choose_the_machine_and_nozzle_profile_used_when),
                fontSize = 13.sp,
                color = scheme.onSurfaceVariant,
            )
            Spacer(Modifier.height(12.dp))
            OutlinedTextField(
                value = query,
                onValueChange = { query = it },
                placeholder = { Text(stringResource(R.string.search_snapmaker_bambu_creality_klipper)) },
                leadingIcon = { Icon(Icons.Filled.Search, contentDescription = null) },
                trailingIcon =
                    if (query.isNotEmpty()) {
                        {
                            IconButton(onClick = { query = "" }) {
                                Icon(Icons.Filled.Close, contentDescription = stringResource(R.string.clear_search))
                            }
                        }
                    } else {
                        null
                    },
                singleLine = true,
                // Keyboards turn a model name into one they know, H2S into H2D.
                keyboardOptions = KeyboardOptions(autoCorrectEnabled = false),
                shape = RoundedCornerShape(Radius.md),
                modifier = Modifier.fillMaxWidth(),
            )
            Spacer(Modifier.height(12.dp))
            LazyColumn(
                modifier =
                    Modifier
                        .fillMaxWidth()
                        .heightIn(min = 180.dp, max = 440.dp),
            ) {
                item(key = "import") {
                    ImportProfilesRow(importing = importing, onClick = { filePicker.launch(arrayOf("*/*")) })
                }
                item(key = "orca_cloud") { OrcaCloudRow(vm) }
                if (filteredImported.isNotEmpty()) {
                    item(key = "hdr_imported") {
                        Spacer(Modifier.height(10.dp))
                        BrandSectionLabel(
                            stringResource(R.string.pi_imported),
                            modifier = Modifier.padding(vertical = 6.dp),
                        )
                    }
                    items(filteredImported, key = { "imp:${it.kind}:${it.name}" }) { item ->
                        val isPrinter = item.kind == ImportedProfiles.Kind.PRINTER
                        ProfilePickerRow(
                            profile = item.name,
                            selected = isPrinter && item.name == selected,
                            onClick = if (isPrinter) ({ onSelect(item.name) }) else null,
                            caption =
                                when (item.kind) {
                                    ImportedProfiles.Kind.PRINTER -> null
                                    ImportedProfiles.Kind.FILAMENT -> stringResource(R.string.filament)
                                    ImportedProfiles.Kind.PROCESS -> stringResource(R.string.process)
                                },
                            onDelete = { confirmDelete = item },
                        )
                    }
                    if (filteredRecommended.isNotEmpty() || filteredOther.isNotEmpty()) {
                        item(key = "gap_imported") { Spacer(Modifier.height(10.dp)) }
                    }
                }
                if (filteredRecommended.isNotEmpty() && filteredOther.isNotEmpty()) {
                    item(key = "hdr_recommended") {
                        BrandSectionLabel(
                            stringResource(R.string.for_this_printer),
                            modifier = Modifier.padding(vertical = 6.dp),
                        )
                    }
                    items(filteredRecommended, key = { "rec:$it" }) { profile ->
                        ProfilePickerRow(
                            profile = profile,
                            selected = profile == selected,
                            onClick = { onSelect(profile) },
                        )
                    }
                    item(key = "hdr_other") {
                        Spacer(Modifier.height(10.dp))
                        BrandSectionLabel(
                            stringResource(R.string.all_profiles),
                            modifier = Modifier.padding(vertical = 6.dp),
                        )
                    }
                }
                items(filteredOther.ifEmpty { filteredRecommended }, key = { "all:$it" }) { profile ->
                    ProfilePickerRow(
                        profile = profile,
                        selected = profile == selected,
                        onClick = { onSelect(profile) },
                    )
                }
                if (filteredRecommended.isEmpty() && filteredOther.isEmpty() && filteredImported.isEmpty()) {
                    item(key = "empty") {
                        Text(
                            stringResource(R.string.ui_no_profiles_matching, trimmed),
                            fontSize = 14.sp,
                            color = scheme.onSurfaceVariant,
                            modifier = Modifier.padding(vertical = 24.dp),
                        )
                    }
                }
            }
            Spacer(Modifier.height(16.dp))
        }
    }

    importResult?.let { ImportResultDialog(it, onDismiss = vm::dismissProfileImportResult) }
    confirmDelete?.let { item ->
        AlertDialog(
            onDismissRequest = { confirmDelete = null },
            title = { Text(stringResource(R.string.pi_delete_title)) },
            text = { Text(item.name) },
            confirmButton = {
                TextButton(onClick = {
                    confirmDelete = null
                    vm.deleteImportedProfile(item)
                }) { Text(stringResource(R.string.delete)) }
            },
            dismissButton = {
                TextButton(onClick = { confirmDelete = null }) { Text(stringResource(R.string.keep)) }
            },
        )
    }
}

@Composable
private fun ImportProfilesRow(
    importing: Boolean,
    onClick: () -> Unit,
) {
    val scheme = MaterialTheme.colorScheme
    Row(
        modifier =
            Modifier
                .fillMaxWidth()
                .clickable(enabled = !importing, onClick = onClick)
                .padding(vertical = 10.dp, horizontal = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (importing) {
            CircularProgressIndicator(modifier = Modifier.size(22.dp), strokeWidth = 2.dp)
        } else {
            Icon(Icons.Filled.Add, contentDescription = null, tint = scheme.primary, modifier = Modifier.size(22.dp))
        }
        Column(modifier = Modifier.weight(1f)) {
            Text(
                stringResource(R.string.pi_import),
                fontSize = 14.sp,
                fontWeight = FontWeight.SemiBold,
                color = scheme.primary,
            )
            Text(stringResource(R.string.pi_import_hint), fontSize = 12.sp, color = scheme.onSurfaceVariant)
        }
    }
}

@Composable
private fun ImportResultDialog(
    result: ImportedProfiles.ImportResult,
    onDismiss: () -> Unit,
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Text(
                if (result.imported.isEmpty()) {
                    stringResource(R.string.pi_nothing_imported)
                } else {
                    pluralStringResource(R.plurals.pi_imported_count, result.imported.size, result.imported.size)
                },
            )
        },
        text = {
            Column(
                modifier = Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                result.imported.forEach { Text(it.name, fontSize = 14.sp) }
                if (result.imported.isNotEmpty() && result.skipped.isNotEmpty()) {
                    BrandSectionLabel(stringResource(R.string.pi_left_out))
                }
                result.skipped.forEach { left ->
                    Column {
                        Text(left.name, fontSize = 14.sp)
                        Text(
                            when (left.reason) {
                                ImportedProfiles.Reason.BUILT_IN -> stringResource(R.string.pi_reason_built_in)
                                ImportedProfiles.Reason.MISSING_PARENT ->
                                    stringResource(R.string.pi_reason_missing_parent, left.parent)
                                ImportedProfiles.Reason.UNSUPPORTED -> stringResource(R.string.pi_reason_unsupported)
                                ImportedProfiles.Reason.UNREADABLE -> stringResource(R.string.pi_reason_unreadable)
                            },
                            fontSize = 12.sp,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                }
                if (result.imported.isEmpty() && result.skipped.isEmpty()) {
                    Text(stringResource(R.string.pi_reason_unsupported))
                }
            }
        },
        confirmButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.ok)) } },
    )
}

@Composable
private fun ProfilePickerRow(
    profile: String,
    selected: Boolean,
    onClick: (() -> Unit)?,
    caption: String? = null,
    onDelete: (() -> Unit)? = null,
) {
    val scheme = MaterialTheme.colorScheme
    Column(modifier = Modifier.fillMaxWidth()) {
        Row(
            modifier =
                Modifier
                    .fillMaxWidth()
                    .clickable(enabled = onClick != null) { onClick?.invoke() }
                    .padding(vertical = if (onDelete == null) 12.dp else 2.dp, horizontal = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = profile,
                    fontSize = 14.sp,
                    fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal,
                    color = if (selected) scheme.primary else scheme.onSurface,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
                if (caption != null) Text(caption, fontSize = 12.sp, color = scheme.onSurfaceVariant)
            }
            if (selected) {
                Icon(
                    imageVector = Icons.Filled.Check,
                    contentDescription = stringResource(R.string.selected),
                    tint = scheme.primary,
                    modifier = Modifier.size(18.dp),
                )
            }
            if (onDelete != null) {
                IconButton(onClick = onDelete) {
                    Icon(
                        imageVector = Icons.Filled.DeleteOutline,
                        contentDescription = stringResource(R.string.delete),
                        tint = scheme.onSurfaceVariant,
                        modifier = Modifier.size(20.dp),
                    )
                }
            }
        }
        HorizontalDivider(color = scheme.outlineVariant.copy(alpha = 0.45f))
    }
}

private fun matchesQuery(
    profile: String,
    query: String,
): Boolean {
    val tokens = query.lowercase().split(Regex("\\s+")).filter { it.isNotBlank() }
    val hay = profile.lowercase()
    return tokens.all { hay.contains(it) }
}
