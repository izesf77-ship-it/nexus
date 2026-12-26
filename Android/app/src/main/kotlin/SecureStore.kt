package nexus.android

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Small Android Keystore-backed store for the session credential.
 *
 * The recovery key is the root credential of an account. It must never be
 * written to SharedPreferences in plaintext. A non-exportable AES-256-GCM key
 * is generated inside AndroidKeyStore; only the IV+ciphertext is persisted.
 * The accessor intentionally never falls back to plaintext: if Keystore is
 * temporarily unavailable, load() returns null and the person signs in again.
 */
class SecureStore private constructor() {
    // Skip Reflector uses companionObjectInstance for Swift static calls.
    companion object {
        private const val KEY_ALIAS = "nexus.session.v1"
        private const val PREFS = "nexus.secure.session"
        private const val KEYSTORE = "AndroidKeyStore"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val GCM_TAG_BITS = 128

        @Volatile
        private var appContext: Context? = null

        fun attach(ctx: Context) {
            appContext = ctx.applicationContext
        }

        private fun prefs(): android.content.SharedPreferences? =
            appContext?.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

        private fun secretKey(): SecretKey {
            val ks = KeyStore.getInstance(KEYSTORE).apply { load(null) }
            (ks.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
            val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE)
            generator.init(
                KeyGenParameterSpec.Builder(
                    KEY_ALIAS,
                    KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
                )
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .setRandomizedEncryptionRequired(true)
                    .build()
            )
            return generator.generateKey()
        }

        @Synchronized
        @JvmStatic
        fun save(name: String, value: String): Boolean {
            if (name.isEmpty()) return false
            return try {
                val cipher = Cipher.getInstance(TRANSFORMATION)
                cipher.init(Cipher.ENCRYPT_MODE, secretKey())
                val iv = cipher.iv
                val encrypted = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
                val packed = ByteArray(iv.size + encrypted.size)
                System.arraycopy(iv, 0, packed, 0, iv.size)
                System.arraycopy(encrypted, 0, packed, iv.size, encrypted.size)
                val encoded = Base64.encodeToString(packed, Base64.NO_WRAP)
                val editor = prefs()?.edit() ?: return false
                editor.putString(name, encoded)
                // The replacement must survive process death before the server switches keys.
                if (name == "session.pendingRecovery" || name == "session.registration.v1" || name == "session.resume.v1" || name == "session.autoLogin") editor.commit()
                else { editor.apply(); true }
            } catch (_: Exception) {
                false
            }
        }

        @Synchronized
        @JvmStatic
        fun load(name: String): String? {
            if (name.isEmpty()) return null
            return try {
                val encoded = prefs()?.getString(name, null) ?: return null
                val packed = Base64.decode(encoded, Base64.NO_WRAP)
                if (packed.size <= 12) return null
                val iv = packed.copyOfRange(0, 12)
                val ciphertext = packed.copyOfRange(12, packed.size)
                val cipher = Cipher.getInstance(TRANSFORMATION)
                cipher.init(Cipher.DECRYPT_MODE, secretKey(), GCMParameterSpec(GCM_TAG_BITS, iv))
                String(cipher.doFinal(ciphertext), Charsets.UTF_8)
            } catch (_: Exception) {
                null
            }
        }

        @Synchronized
        @JvmStatic
        fun delete(name: String): Boolean {
            return try {
                val editor = prefs()?.edit() ?: return false
                editor.remove(name)
                if (name == "session.registration.v1" || name == "session.resume.v1" || name == "session.autoLogin") return editor.commit()
                editor.apply()
                true
            } catch (_: Exception) {
                false
            }
        }
    }
}
