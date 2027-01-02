package com.stepanok.bulava.ui.automations

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.addPathNodes
import androidx.compose.ui.unit.dp
import com.stepanok.bulava.ui.theme.Icons

private fun stroke(name: String, path: String): ImageVector =
    ImageVector.Builder(name, 24.dp, 24.dp, 24f, 24f).apply {
        addPath(pathData = addPathNodes(path), fill = null, stroke = SolidColor(Color.Black),
            strokeLineWidth = 1.8f, strokeLineCap = StrokeCap.Round, strokeLineJoin = StrokeJoin.Round)
    }.build()

private val facts = mapOf(
    "folder" to stroke("folder", "M3 7a2 2 0 0 1 2-2h5l2 2h7a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"),
    "tray" to stroke("tray", "M3 13l4-8h10l4 8v6H3z M3 13h5l2 3h4l2-3h5"),
    "eye" to stroke("eye", "M2 12Q12-2 22 12Q12 26 2 12z M15 12a3 3 0 1 1-6 0a3 3 0 1 1 6 0"),
    "tools" to Icons.Tune,
    "check" to Icons.Check,
    "branch" to stroke("branch", "M6 4v12 M8 18a2 2 0 1 1-4 0a2 2 0 1 1 4 0 M6 16c0-6 12-2 12-10 M15 8l3-3 3 3"),
    "ask" to stroke("ask", "M5 4h14a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H9l-5 3v-3l-1-2V6a2 2 0 0 1 2-2z M10 9a2 2 0 1 1 3 2l-1 1 M12 15v.1"),
    "report" to Icons.Document,
    "quiet" to stroke("quiet", "M4 4l16 16 M6 9v5l-2 3h13 M10 5a6 6 0 0 1 8 6v2 M10 20q2 2 4 0"),
    "calendar" to stroke("calendar", "M4 6h16v14H4z M4 10h16 M8 4v4 M16 4v4"),
    "warning" to Icons.Warning,
)

internal fun factIcon(name: String): ImageVector = facts[name] ?: Icons.Info
