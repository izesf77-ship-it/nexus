package nexus.android

import java.util.Locale

/**
 * Чистые правила записи видеокружка: порог минимальной длительности, лимит,
 * классификация свайпа «влево — отмена / вверх — фиксация» и формат таймера.
 *
 * Вынесены из [VideoNoteRecordActivity], чтобы их можно было проверить без
 * камеры, разрешений и Android-жизненного цикла (в модуле пока нет тестовой
 * инфраструктуры; при её появлении это первое, что стоит покрыть).
 */
internal object RecordingGesturePolicy {
    /** Кружок короче полусекунды — случайный тап, а не сообщение. */
    const val MIN_SECONDS = 0.5
    /** Верхняя граница кружка; совпадает с iOS NXMediaLimits.videoNoteSeconds. */
    const val MAX_SECONDS = 60.0

    /** Свайп влево дальше этого расстояния (dp) вооружает отмену. */
    const val CANCEL_DP = 84f
    /** Свайп вверх дальше этого расстояния (dp) фиксирует запись. */
    const val LOCK_DP = 56f

    enum class Swipe { NONE, CANCEL, LOCK }

    /**
     * Куда ушёл палец относительно точки старта. Диагональ вверх-влево
     * трактуется по большей оси: заметно выше, чем левее — фиксация; иначе
     * отмена. После фиксации Activity больше не вызывает classify().
     */
    fun classify(dxPx: Float, dyPx: Float, density: Float): Swipe {
        val scale = if (density > 0f) density else 1f
        val up = dyPx <= -LOCK_DP * scale
        val left = dxPx <= -CANCEL_DP * scale
        return when {
            up && (!left || -dyPx >= -dxPx) -> Swipe.LOCK
            left -> Swipe.CANCEL
            else -> Swipe.NONE
        }
    }

    /** Минимальная длительность, при которой файл вообще показываем. */
    fun accepted(durationSeconds: Double): Boolean =
        durationSeconds.isFinite() && durationSeconds >= MIN_SECONDS

    /** Таймер в формате m:ss с усечением: 0.9 с ещё показываются как 0:00. */
    fun clock(seconds: Double): String {
        val safe = if (seconds.isFinite()) seconds.coerceAtLeast(0.0) else 0.0
        val total = minOf(safe, MAX_SECONDS).toInt()
        return String.format(Locale.US, "%d:%02d", total / 60, total % 60)
    }

    /** Прогресс кольца записи 0…1. */
    fun progress(seconds: Double): Float {
        if (!seconds.isFinite() || seconds <= 0.0) return 0f
        return (seconds / MAX_SECONDS).toFloat().coerceIn(0f, 1f)
    }
}
