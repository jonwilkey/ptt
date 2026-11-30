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

/** How often a ringing normal page repeats its sound and vibration. */
@Suppress("MagicNumber")
enum class NormalRepeat(val intervalMs: Long?) {
    ONCE(null),
    EVERY_15_S(15_000L),
    EVERY_30_S(30_000L),
    EVERY_60_S(60_000L)
}

/** The pause between rounds of the urgent sound. */
@Suppress("MagicNumber")
enum class UrgentGap(val ms: Long) {
    NONE(0L),
    S3(3_000L),
    S10(10_000L)
}

/**
 * Per-phone alert settings (ADR 0017). The defaults are what the app did before settings existed. Stored as
 * the user chose them; [effective] is what the engine acts on.
 */
data class AlertSettings(
    val normalSound: AlertSoundChoice = AlertSoundChoice.Default,
    val normalVibration: AlertVibration = AlertVibration.SHORT,
    val normalRepeat: NormalRepeat = NormalRepeat.EVERY_30_S,
    val urgentSound: AlertSoundChoice = AlertSoundChoice.Default,
    val urgentVibration: AlertVibration = AlertVibration.LONG,
    val urgentGap: UrgentGap = UrgentGap.S3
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
