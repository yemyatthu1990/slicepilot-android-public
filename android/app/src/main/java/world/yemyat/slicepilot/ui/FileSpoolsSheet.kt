package world.yemyat.slicepilot.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowForward
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import world.yemyat.slicepilot.R
import world.yemyat.slicepilot.cloud.LoadedTray
import world.yemyat.slicepilot.ui.theme.BrandButton
import world.yemyat.slicepilot.ui.theme.ButtonRole
import world.yemyat.slicepilot.ui.theme.ButtonSize
import world.yemyat.slicepilot.ui.theme.LanternGold
import world.yemyat.slicepilot.ui.theme.Radius
import world.yemyat.slicepilot.ui.theme.Space
import world.yemyat.slicepilot.ui.theme.filamentColor

/**
 * The spools a finished g-code prints from. Print opens it when the printer has other ones than the
 * file was sliced for, and then prints or not; the file's spool chips open it to pick by hand.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun FileSpoolsSheet(
    check: SpoolCheck,
    onPick: (Int, FilamentSlot) -> Unit,
    onConfirm: () -> Unit,
    onDismiss: () -> Unit,
) {
    val scheme = MaterialTheme.colorScheme
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = scheme.surface,
    ) {
        Column(
            modifier =
                Modifier
                    .fillMaxWidth()
                    .navigationBarsPadding()
                    .verticalScroll(rememberScrollState())
                    .padding(start = Space.lg, end = Space.lg, bottom = Space.lg),
            verticalArrangement = Arrangement.spacedBy(Space.md),
        ) {
            Text(
                stringResource(if (check.printing) R.string.ui_check_spools else R.string.ps_ams_filament_map),
                style = MaterialTheme.typography.titleLarge,
            )
            if (check.printing) {
                Text(
                    stringResource(if (check.canPick) R.string.ui_spools_changed else R.string.ui_spools_changed_in_gcode),
                    style = MaterialTheme.typography.bodyMedium,
                    color = scheme.onSurfaceVariant,
                )
            }
            Column(verticalArrangement = Arrangement.spacedBy(Space.sm)) {
                check.rows.filter { it.used }.forEach { row ->
                    val fits = MultiColourMapping.typesCompatible(row.modelType, row.spoolType)
                    FilamentSlotRow(
                        assignment = row,
                        subtitle = if (fits) row.modelType else stringResource(R.string.ui_sliced_for_not, row.modelType, row.spoolType),
                        subtitleColor = if (fits) scheme.onSurfaceVariant else scheme.error,
                        trays = check.trays,
                        onSelectSlot = if (check.canPick) ({ onPick(row.modelIndex, it) }) else null,
                    )
                }
            }
            if (check.printing) {
                BrandButton(
                    text = stringResource(if (check.canPick) R.string.print else R.string.print_anyway),
                    onClick = onConfirm,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
            BrandButton(
                text = stringResource(if (check.printing) R.string.cancel else R.string.done),
                onClick = if (check.printing) onDismiss else onConfirm,
                role = if (check.printing) ButtonRole.Secondary else ButtonRole.Primary,
                height = ButtonSize.Medium,
                modifier = Modifier.fillMaxWidth(),
            )
        }
    }
}

/**
 * One filament of a print and the spool it draws from; a tap lists the other spools. Without
 * [onSelectSlot] it only names the slot.
 */
@Composable
internal fun FilamentSlotRow(
    assignment: ResolvedFilamentAssignment,
    subtitle: String,
    trays: List<LoadedTray>,
    onSelectSlot: ((FilamentSlot) -> Unit)?,
    modifier: Modifier = Modifier,
    subtitleColor: Color = MaterialTheme.colorScheme.onSurfaceVariant,
) {
    val scheme = MaterialTheme.colorScheme
    val slots = remember(trays) { MultiColourMapping.availableSlots(trays) }
    val trayBySlot = remember(trays) { trays.associateBy { FilamentSlot(it.canvasId, it.trayId) } }
    val multiCanvas = remember(slots) { slots.map { it.canvasId }.distinct().size > 1 }
    var menuOpen by remember(assignment.modelIndex) { mutableStateOf(false) }
    val modelDot = filamentColor(assignment.modelColorHex) ?: scheme.primary
    val spoolDot = filamentColor(assignment.spoolColorHex) ?: modelDot
    val slotTag = MultiColourMapping.formatSlotTag(assignment.slot, multiCanvas)
    val tray = trayBySlot[assignment.slot]
    val spoolWord = stringResource(R.string.ps_spool)
    val slotSummary =
        when {
            onSelectSlot == null -> stringResource(R.string.ps_slot_n, assignment.slot.trayId + 1)
            tray != null -> "$slotTag \u00b7 ${tray.type.ifBlank { tray.name.ifBlank { spoolWord } }}"
            else -> stringResource(R.string.ps_slot_n_type, assignment.slot.trayId + 1, assignment.spoolType)
        }

    Row(
        modifier =
            modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(Radius.sm))
                .background(scheme.surfaceVariant.copy(alpha = 0.45f))
                .border(1.dp, LanternGold.copy(alpha = 0.16f), RoundedCornerShape(Radius.sm))
                .clickable(enabled = onSelectSlot != null) { menuOpen = true }
                .padding(horizontal = 12.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        ColourDot(modelDot, 18.dp)
        Column(Modifier.weight(1f)) {
            Text(
                stringResource(R.string.ps_colour_n, assignment.modelIndex + 1),
                fontSize = 13.sp,
                fontWeight = FontWeight.SemiBold,
                color = scheme.onSurface,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Text(
                subtitle,
                fontSize = 11.sp,
                color = subtitleColor,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
        }
        Icon(
            Icons.AutoMirrored.Filled.ArrowForward,
            contentDescription = null,
            modifier = Modifier.size(16.dp),
            tint = scheme.onSurfaceVariant,
        )
        Box {
            Surface(
                shape = RoundedCornerShape(10.dp),
                color = scheme.surface,
                border = BorderStroke(1.dp, LanternGold.copy(alpha = 0.25f)),
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    if (onSelectSlot != null) ColourDot(spoolDot, 12.dp)
                    Text(
                        slotSummary,
                        fontSize = 12.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = scheme.onSurface,
                        maxLines = 1,
                    )
                }
            }
            DropdownMenu(
                expanded = menuOpen,
                onDismissRequest = { menuOpen = false },
            ) {
                slots.forEach { candidate ->
                    val ct = trayBySlot[candidate]
                    val tag = MultiColourMapping.formatSlotTag(candidate, multiCanvas)
                    val cDot = filamentColor(ct?.colorHex)
                    val label =
                        if (ct != null) {
                            "$tag \u00b7 ${ct.type.ifBlank { ct.name.ifBlank { spoolWord } }}"
                        } else {
                            stringResource(R.string.ps_slot_n, candidate.trayId + 1)
                        }
                    DropdownMenuItem(
                        text = {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                if (cDot != null) ColourDot(cDot, 14.dp)
                                Text(
                                    label,
                                    fontWeight = if (candidate == assignment.slot) FontWeight.Bold else FontWeight.Normal,
                                )
                            }
                        },
                        onClick = {
                            menuOpen = false
                            onSelectSlot?.invoke(candidate)
                        },
                    )
                }
            }
        }
    }
}

@Composable
private fun ColourDot(
    color: Color,
    size: Dp,
) {
    Box(
        Modifier
            .size(size)
            .clip(CircleShape)
            .background(color)
            .border(1.dp, MaterialTheme.colorScheme.outline.copy(alpha = 0.35f), CircleShape),
    )
}
