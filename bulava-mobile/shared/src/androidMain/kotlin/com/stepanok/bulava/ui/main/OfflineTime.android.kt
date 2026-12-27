package com.stepanok.bulava.ui.main

import java.text.DateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale

internal actual fun offlineTime(ms: Long, language: String): String {
    val locale = Locale.forLanguageTag(language)
    val now = Calendar.getInstance()
    val then = Calendar.getInstance().apply { timeInMillis = ms }
    val today = now.get(Calendar.YEAR) == then.get(Calendar.YEAR) &&
        now.get(Calendar.DAY_OF_YEAR) == then.get(Calendar.DAY_OF_YEAR)
    return if (today) DateFormat.getTimeInstance(DateFormat.SHORT, locale).format(Date(ms))
    else DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT, locale).format(Date(ms))
}
