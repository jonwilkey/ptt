package com.example.ptt.data

/** What plays for a page: nothing, the level's default sound, or a sound the user picked (a content URI). */
sealed interface AlertSoundChoice {
    data object Off : AlertSoundChoice

    data object Default : AlertSoundChoice

    data class Custom(val uri: String) : AlertSoundChoice
}

/** A vibration pattern (milliseconds: off, buzz, pause, buzz ...); [OFF] has none. */
enum class AlertVibration(val pattern: LongArray) {
    OFF(longArrayOf()),

    /** Off, buzz, pause, buzz: a short double tap. */
    @Suppress("MagicNumber")
    SHORT(longArrayOf(0, 200, 120, 200)),

    /** Three long, strong buzzes. */
    @Suppress("MagicNumber")
    LONG(longArrayOf(0, 900, 300, 900, 300, 900))
}

/** A setting's slider (ADR 0019): whole seconds from 0 to [max] in steps of [step], its only legal values. */
class SecondSteps(val step: Int, val max: Int) {
    /** The slider positions strictly between its two ends, as Material3's `Slider(steps = ...)` counts them. */
    val between: Int get() = max / step - 1

    /** The legal value nearest [seconds]; a value outside 0..[max] clamps to the nearer end. */
    fun snap(seconds: Int): Int = (seconds.coerceIn(0, max) + step / 2) / step * step
}

private const val MS_PER_S = 1_000L

/** How often a ringing normal page repeats its sound and vibration: [ONCE], or every 5 to 60 s in 5 s steps. */
@JvmInline
value class NormalRepeat private constructor(val seconds: Int) {
    /** Milliseconds between rounds; null for [ONCE]. */
    val intervalMs: Long? get() = if (seconds == 0) null else seconds * MS_PER_S

    companion object {
        val STEPS = SecondSteps(step = 5, max = 60)
        val ONCE = NormalRepeat(0)
        val DEFAULT = NormalRepeat(30)

        fun of(seconds: Int) = NormalRepeat(STEPS.snap(seconds))
    }
}

/** The pause between rounds of the urgent sound: [NONE], or 1 to 10 s in 1 s steps. */
@JvmInline
value class UrgentGap private constructor(val seconds: Int) {
    val ms: Long get() = seconds * MS_PER_S

    companion object {
        val STEPS = SecondSteps(step = 1, max = 10)
        val NONE = UrgentGap(0)
        val DEFAULT = UrgentGap(3)

        fun of(seconds: Int) = UrgentGap(STEPS.snap(seconds))
    }
}

/**
 * Per-phone alert settings (ADR 0017). The defaults are what the app did before settings existed. Stored as
 * the user chose them; [effective] is what the engine acts on.
 */
data class AlertSettings(
    val normalSound: AlertSoundChoice = AlertSoundChoice.Default,
    val normalVibration: AlertVibration = AlertVibration.SHORT,
    val normalRepeat: NormalRepeat = NormalRepeat.DEFAULT,
    val urgentSound: AlertSoundChoice = AlertSoundChoice.Default,
    val urgentVibration: AlertVibration = AlertVibration.LONG,
    val urgentGap: UrgentGap = UrgentGap.DEFAULT
) {
    /** An urgent page cannot be fully silent: sound Off together with vibration Off reads as the defaults. */
    fun effective(): AlertSettings {
        if (urgentSound != AlertSoundChoice.Off || urgentVibration != AlertVibration.OFF) return this
        val defaults = AlertSettings()
        return copy(urgentSound = defaults.urgentSound, urgentVibration = defaults.urgentVibration)
    }
}

private const val OFF = "off"
private const val DEFAULT = "default"
private const val URI_PREFIX = "uri:"

internal fun AlertSoundChoice.encode(): String = when (this) {
    AlertSoundChoice.Off -> OFF
    AlertSoundChoice.Default -> DEFAULT
    is AlertSoundChoice.Custom -> URI_PREFIX + uri
}

/** Unknown or corrupt text reads as [AlertSoundChoice.Default]. */
internal fun decodeSound(text: String?): AlertSoundChoice = when {
    text == OFF -> AlertSoundChoice.Off

    text != null && text.startsWith(URI_PREFIX) && text.length > URI_PREFIX.length ->
        AlertSoundChoice.Custom(text.substring(URI_PREFIX.length))

    else -> AlertSoundChoice.Default
}

internal inline fun <reified E : Enum<E>> decodeEnum(text: String?, default: E): E =
    enumValues<E>().firstOrNull { it.name == text } ?: default
