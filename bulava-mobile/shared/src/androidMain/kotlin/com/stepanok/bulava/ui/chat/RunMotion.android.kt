package com.stepanok.bulava.ui.chat

internal actual fun runMotionAllowed(): Boolean = android.animation.ValueAnimator.areAnimatorsEnabled()
