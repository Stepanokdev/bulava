package com.stepanok.bulava.ui.chat

@OptIn(kotlinx.cinterop.ExperimentalForeignApi::class)
internal actual fun runMotionAllowed(): Boolean = !platform.UIKit.UIAccessibilityIsReduceMotionEnabled()
