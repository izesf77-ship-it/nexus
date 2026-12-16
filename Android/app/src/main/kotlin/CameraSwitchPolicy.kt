package nexus.android

import io.livekit.android.room.track.CameraPosition
import livekit.org.webrtc.CameraEnumerator

/**
 * Чистая политика переключения камеры Android-звонка.
 *
 * Вынесена из [LiveKitCallSession], чтобы правила «следующая позиция» и
 * «менять состояние только по подтверждению» можно было проверить без
 * LiveKit Room и реальной камеры (юнит-тестом, когда в Android-модуле
 * появится тестовая инфраструктура).
 *
 * Правило то же, что на iOS: позиция и зеркало меняются только тогда, когда
 * камера подтвердила переключение на запрошенную сторону. Ошибка или
 * неожиданный ответ оставляют прежнее состояние.
 */
internal object CameraSwitchPolicy {
    /**
     * Следующая позиция. Неизвестная текущая позиция трактуется как
     * фронтальная: это дефолт LiveKit при создании camera-трека.
     */
    fun target(current: CameraPosition?): CameraPosition =
        if (current == CameraPosition.FRONT) CameraPosition.BACK else CameraPosition.FRONT

    /**
     * Подтверждённая сторона камеры или null, если камера не ответила или
     * сообщила не ту сторону, которую просили. null — не успех: вызывающий
     * обязан оставить прежние frontCamera/зеркало.
     */
    fun resolve(requestedFront: Boolean, reportedFront: Boolean?): Boolean? =
        if (reportedFront != null && reportedFront == requestedFront) reportedFront else null

    /**
     * id первой камеры с нужной позицией. fallback на «любую камеру» здесь
     * намеренно отсутствует: SDK-шный switchCamera при ненайденной позиции
     * молча переключает на следующую камеру, а нам нужна честная ошибка.
     */
    fun findDeviceId(enumerator: CameraEnumerator, position: CameraPosition): String? {
        for (id in enumerator.deviceNames) {
            val matches = when (position) {
                CameraPosition.FRONT -> enumerator.isFrontFacing(id)
                CameraPosition.BACK -> enumerator.isBackFacing(id)
            }
            if (matches) return id
        }
        return null
    }
}
