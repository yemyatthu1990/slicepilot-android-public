package world.yemyat.slicepilot.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CollectionsBookmark
import androidx.compose.material.icons.filled.FolderOpen
import androidx.compose.material.icons.filled.Home
import androidx.compose.material.icons.filled.Print
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.FloatingActionButton
import androidx.compose.material3.FloatingActionButtonDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.NavigationRail
import androidx.compose.material3.NavigationRailItem
import androidx.compose.material3.NavigationRailItemDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.VerticalDivider
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.annotation.StringRes
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import world.yemyat.slicepilot.R
import world.yemyat.slicepilot.ui.theme.LanternGold
import androidx.lifecycle.compose.collectAsStateWithLifecycle

/**
 * The app's top-level destinations. Every other [Screen] is a task flow (print
 * setup, slice, slicing, preview, printing, device status): those keep their own
 * back navigation and hide this bar.
 */
enum class AppTab(
    @param:StringRes val labelRes: Int,
    val icon: ImageVector,
    val target: Screen,
) {
    HOME(R.string.home, Icons.Filled.Home, Screen.Home),
    PRINTER(R.string.printer, Icons.Filled.Print, Screen.Printer),
    FILES(R.string.files, Icons.Filled.CollectionsBookmark, Screen.Library),
    ;

    companion object {
        /** The tab to highlight for [screen], or null while a task flow is open. */
        fun forScreen(screen: Screen): AppTab? = values().firstOrNull { it.target == screen }
    }
}

/**
 * Bottom navigation — Home / Printer / Files.
 *
 * Home carries the model feed (search, popular rails, one block per site), so
 * the old Find tab would only have shown the same content one tap deeper.
 */
@Composable
fun AppTabBar(
    vm: AppViewModel,
    modifier: Modifier = Modifier,
) {
    val screen by vm.screen.collectAsStateWithLifecycle()
    val selected = AppTab.forScreen(screen) ?: return
    val barColors =
        NavigationBarItemDefaults.colors(
            selectedIconColor = MaterialTheme.colorScheme.onSecondaryContainer,
            selectedTextColor = MaterialTheme.colorScheme.onSurface,
            indicatorColor = MaterialTheme.colorScheme.secondaryContainer,
            unselectedIconColor = MaterialTheme.colorScheme.onSurfaceVariant,
            unselectedTextColor = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    Column(modifier = modifier) {
        HorizontalDivider(thickness = 1.dp, color = LanternGold.copy(alpha = 0.22f))
        NavigationBar(
            containerColor = MaterialTheme.colorScheme.surface,
            tonalElevation = 0.dp,
        ) {
            AppTab.values().forEach { tab ->
                NavigationBarItem(
                    selected = tab == selected,
                    onClick = { vm.openScreen(tab.target) },
                    icon = { Icon(tab.icon, contentDescription = stringResource(tab.labelRes)) },
                    label = { Text(stringResource(tab.labelRes)) },
                    colors = barColors,
                )
            }
        }
    }
}

/**
 * Shown at the bottom of every tab while the user looks for one more model for the plate
 * ([AppViewModel.findModelToAdd]): what the next pick is for, and the way back without one.
 */
@Composable
fun AddToPlateBar(
    vm: AppViewModel,
    /** False next to the navigation rail, where nothing below keeps clear of the system bar. */
    aboveTabs: Boolean,
) {
    val adding by vm.addingToPlate.collectAsStateWithLifecycle()
    val screen by vm.screen.collectAsStateWithLifecycle()
    if (!adding || AppTab.forScreen(screen) == null) return
    val scheme = MaterialTheme.colorScheme
    Surface(color = scheme.secondaryContainer, contentColor = scheme.onSecondaryContainer) {
        Row(
            modifier =
                Modifier
                    .fillMaxWidth()
                    .then(if (aboveTabs) Modifier else Modifier.navigationBarsPadding())
                    .padding(start = 16.dp, end = 8.dp, top = 4.dp, bottom = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text(
                stringResource(R.string.br_pick_model_to_add),
                style = MaterialTheme.typography.bodyMedium,
                modifier = Modifier.weight(1f),
            )
            TextButton(
                onClick = { vm.openPrintSetup() },
                colors = ButtonDefaults.textButtonColors(contentColor = scheme.onSecondaryContainer),
            ) {
                Text(stringResource(R.string.br_back_to_plate), fontWeight = FontWeight.Bold)
            }
        }
    }
}

/**
 * Leading navigation rail for Medium and Expanded widths (>= 600dp), per Material 3
 * adaptive navigation guidelines. Houses the primary "Local model" FAB in the rail header
 * on Home so it never overlaps feed cards on tablets.
 */
@Composable
fun AppNavigationRail(
    vm: AppViewModel,
    onPickLocalFile: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val screen by vm.screen.collectAsStateWithLifecycle()
    val selected = AppTab.forScreen(screen) ?: return
    val railColors =
        NavigationRailItemDefaults.colors(
            selectedIconColor = MaterialTheme.colorScheme.onSecondaryContainer,
            selectedTextColor = MaterialTheme.colorScheme.onSurface,
            indicatorColor = MaterialTheme.colorScheme.secondaryContainer,
            unselectedIconColor = MaterialTheme.colorScheme.onSurfaceVariant,
            unselectedTextColor = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    Row(modifier = modifier.fillMaxHeight()) {
        NavigationRail(
            containerColor = MaterialTheme.colorScheme.surface,
            header = {
                // Keep the primary "Local model" FAB pinned in the rail header across all
                // top-level tabs so navigation destinations never shift vertically on tab switch.
                FloatingActionButton(
                    onClick = onPickLocalFile,
                    shape = RoundedCornerShape(16.dp),
                    containerColor = MaterialTheme.colorScheme.primary,
                    contentColor = MaterialTheme.colorScheme.onPrimary,
                    elevation = FloatingActionButtonDefaults.elevation(defaultElevation = 2.dp),
                    modifier = Modifier.padding(top = 12.dp, bottom = 8.dp),
                ) {
                    Icon(Icons.Filled.FolderOpen, contentDescription = stringResource(R.string.local_model))
                }
            },
        ) {
            Spacer(Modifier.height(8.dp))
            AppTab.values().forEach { tab ->
                NavigationRailItem(
                    selected = tab == selected,
                    onClick = { vm.openScreen(tab.target) },
                    icon = { Icon(tab.icon, contentDescription = stringResource(tab.labelRes)) },
                    label = { Text(stringResource(tab.labelRes)) },
                    alwaysShowLabel = true,
                    colors = railColors,
                )
            }
        }
        VerticalDivider(
            modifier = Modifier.fillMaxHeight(),
            thickness = 1.dp,
            color = LanternGold.copy(alpha = 0.22f),
        )
    }
}
