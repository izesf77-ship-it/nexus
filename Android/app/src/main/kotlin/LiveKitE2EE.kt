package nexus.android

import android.util.Base64
import android.util.Log
import io.livekit.android.e2ee.BaseKeyProvider
import io.livekit.android.e2ee.E2EEOptions
import io.livekit.android.e2ee.KeyProviderKeySize
import livekit.org.webrtc.FrameCryptorKeyDerivationAlgorithm

/**
 * E2EE-ключ звонка: транспорт Swift → Kotlin, валидация и настройка LiveKit
 * Android SDK (frame cryptor, insertable streams).
 *
 * Единственный источник ключа — MLS-exporter ядра NEXUS
 * (`nexus_export_call_key`, docs/calls/E2EE.md). Сервер и LiveKit ключ не видят.
 * На Android ключ уже умеет выводить общий `NexusCore.CryptoBridge`
 * (`exportCallKey(groupId:callId:)` поверх C ABI), поэтому вызывающий Swift-слой
 * отдаёт готовые 32 байта; сам Kotlin-слой ключ не выводит — он его только
 * доставляет в SDK и стирает.
 *
 * Контракт (совпадает с iOS-адаптером, LiveKit Swift SDK 2.21.0,
 * `BaseKeyProvider(isSharedKey: true)` + `setKey(keyData:)`):
 *
 *  - ключ — ровно 32 сырых байта; между Swift и Kotlin он едет как
 *    Base64URL без padding (ASCII-строка безопасно проходит через
 *    AnyDynamicObject и Intent extras), в SDK обеих платформ попадают одни и
 *    те же 32 байта: iOS `setKey(keyData:)`, Android
 *    `FrameCryptorKeyProvider.setSharedKey(0, bytes)` через
 *    [BaseKeyProvider.rtcKeyProvider];
 *  - AES-GCM — 128 бит (`KeyProviderKeySize.BITS_128`): это дефолт iOS SDK
 *    2.21.0, прибитого в ios/project.yml. Менять размер ключа можно только
 *    одновременно на iOS и Android, иначе участники не расшифруют друг друга;
 *  - остальные параметры frame cryptor равны iOS-дефолтам: salt
 *    `LKFrameEncryptionKey`, magic `LK-ROCKS`, keyRingSize 16, PBKDF2,
 *    failureTolerance -1, ratchetWindowSize 0 (в shared-key режиме авто-ratchet
 *    выключен — ротацию делает MLS-эпоха, docs/calls/E2EE.md §5.5/§7.3);
 *  - ключ не логируется, не попадает в UI/события и затирается сразу после
 *    передачи в SDK ([zeroize]); повторно вывести/принять ключ для того же
 *    call_id после конца звонка нельзя (это делает Rust-реестр на стороне
 *    вызывающего слоя через `nexus_retire_call_key`).
 *
 * Fail closed: [buildOptions] возвращает null при отсутствии/неверной длине
 * ключа или если SDK не принял его. Вызывающий слой обязан завершить звонок,
 * а не поднимать комнату без E2EE.
 */
object LiveKitE2EE {
    private const val TAG = "NexusLiveKitE2EE"

    /** Длина ключа: AES-256 master material MLS-exporter, 32 байта. */
    const val KEY_BYTES: Int = 32

    /** Индекс ключа в shared-key ring (ротация по MLS-эпохам — отдельная задача). */
    const val KEY_INDEX: Int = 0

    /**
     * Верхняя граница `call_id` (как `MAX_CALL_ID_LEN` в crates/nexus-crypto):
     * ключ привязан к call_id, поэтому id обязан иметься и быть разумным.
     */
    const val MAX_CALL_ID_BYTES: Int = 128

    // Дефолты iOS SDK 2.21.0 (KeyProviderOptions). Держим их явно, чтобы смена
    // дефолта в одной из SDK не сломала интероп молча.
    private const val RATCHET_SALT = "LKFrameEncryptionKey"
    private const val MAGIC_BYTES = "LK-ROCKS"
    private const val RATCHET_WINDOW_SIZE = 0
    private const val FAILURE_TOLERANCE = -1
    private const val KEY_RING_SIZE = 16
    private const val DISCARD_FRAME_WHEN_CRYPTOR_NOT_READY = false

    /**
     * `call_id` сервера NEXUS — opaque UTF-8 id (ULID). Пустой/слишком длинный
     * id — ошибка аргументов: ключ выводится именно на этот id.
     */
    @JvmStatic
    fun validateCallID(callID: String): Boolean {
        val size = callID.toByteArray(Charsets.UTF_8).size
        return size in 1..MAX_CALL_ID_BYTES
    }

    /**
     * Base64URL (без padding) → 32 сырых байта. null — строка пустая, не
     * декодируется или даёт не 32 байта. Ключ никогда не логируется.
     */
    @JvmStatic
    fun decodeKey(encoded: String): ByteArray? {
        if (encoded.isBlank()) return null
        val decoded = try {
            Base64.decode(normalizeBase64URL(encoded), Base64.NO_WRAP)
        } catch (e: IllegalArgumentException) {
            Log.w(TAG, "e2ee key is not valid base64url: ${e.javaClass.simpleName}")
            return null
        }
        if (decoded.size != KEY_BYTES) {
            // Не логируем ни длину ключа в байтах значения, ни сам ключ: только факт.
            Log.w(TAG, "e2ee key has wrong length")
            return null
        }
        return decoded
    }

    @JvmStatic
    fun isUsableKey(key: ByteArray?): Boolean = key != null && key.size == KEY_BYTES

    /** Затирает ключ в памяти. Вызывать после передачи в SDK и в любом отказе. */
    @JvmStatic
    fun zeroize(key: ByteArray?) {
        key?.fill(0)
    }

    /**
     * Создаёт `E2EEOptions` с shared-key провайдером и уже установленным ключом.
     * null — ключ не принят (fail closed): вызывающий обязан завершить звонок,
     * комнату без E2EE не создавать.
     */
    @JvmStatic
    fun buildOptions(key: ByteArray): E2EEOptions? {
        if (!isUsableKey(key)) return null
        val provider = try {
            BaseKeyProvider(
                ratchetSalt = RATCHET_SALT,
                uncryptedMagicBytes = MAGIC_BYTES,
                ratchetWindowSize = RATCHET_WINDOW_SIZE,
                enableSharedKey = true,
                failureTolerance = FAILURE_TOLERANCE,
                keyRingSize = KEY_RING_SIZE,
                discardFrameWhenCryptorNotReady = DISCARD_FRAME_WHEN_CRYPTOR_NOT_READY,
                keyDerivationAlgorithm = FrameCryptorKeyDerivationAlgorithm.PBKDF2,
                keySize = KeyProviderKeySize.BITS_128,
            )
        } catch (e: Throwable) {
            Log.e(TAG, "frame cryptor provider failed: ${e.javaClass.simpleName}")
            return null
        }
        // Сырые байты кладём прямо в WebRTC key provider: BaseKeyProvider.setSharedKey
        // принимает String и делает toByteArray() (UTF-8), что для произвольных
        // 32 байт необратимо. iOS-адаптер кладёт в SDK именно сырые байты, поэтому
        // обходим строковую обёртку и зовём rtcKeyProvider.setSharedKey напрямую.
        val material = key.copyOf()
        val installed = try {
            provider.rtcKeyProvider.setSharedKey(KEY_INDEX, material)
        } catch (e: Throwable) {
            Log.e(TAG, "setSharedKey failed: ${e.javaClass.simpleName}")
            false
        } finally {
            material.fill(0)
        }
        if (!installed) return null
        return E2EEOptions(keyProvider = provider)
    }

    /**
     * Base64URL → стандартный Base64 с padding. Android Base64 умеет URL-safe
     * флаг, но нормализация без флагов надёжнее для строк без padding и с ними.
     */
    private fun normalizeBase64URL(encoded: String): String {
        val trimmed = encoded.trim()
        val out = StringBuilder(trimmed.length + 2)
        for (ch in trimmed) {
            out.append(
                when (ch) {
                    '-' -> '+'
                    '_' -> '/'
                    else -> ch
                },
            )
        }
        when (out.length % 4) {
            2 -> out.append("==")
            3 -> out.append('=')
            1 -> return "" // невозможно для валидного base64: decode бросит и вернёт null
        }
        return out.toString()
    }
}
