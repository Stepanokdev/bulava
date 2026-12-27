package com.stepanok.bulava.ui.main

import platform.Foundation.*

internal actual fun offlineTime(ms: Long, language: String): String {
    val date = NSDate.dateWithTimeIntervalSince1970(ms / 1000.0)
    val formatter = NSDateFormatter()
    formatter.locale = NSLocale(localeIdentifier = language)
    formatter.timeStyle = NSDateFormatterShortStyle
    formatter.dateStyle = if (NSCalendar.currentCalendar.isDateInToday(date))
        NSDateFormatterNoStyle else NSDateFormatterMediumStyle
    return formatter.stringFromDate(date)
}
