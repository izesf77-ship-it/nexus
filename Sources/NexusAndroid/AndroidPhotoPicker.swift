//
//  AndroidPhotoPicker.swift
//  NexusAndroid
//
//  Системный выбор изображения. SkipUI не даёт PhotosPicker, поэтому здесь
//  тонкая обёртка над ActivityResultRegistry: тот же контракт GetContent,
//  который использует любое Android-приложение, без разрешений на галерею —
//  пользователь сам выбирает файл, и приложение получает только его.
//
//  Регистрация идёт через реестр активити, а не через
//  `registerForActivityResult`: последний обязан вызываться до onStart, а
//  экран чата открывается позже. Реестр допускает регистрацию в любой момент.
//

import Foundation
import SwiftUI

#if os(Android)
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import androidx.activity.result.ActivityResultRegistry
import androidx.activity.result.contract.ActivityResultContracts
#endif

enum AndroidPhotoPicker {
    /// Открывает галерею и отдаёт байты выбранного изображения. Колбэк
    /// вызывается один раз; отмена не вызывает ничего.
    static func pickImage(onPicked: @escaping (Data) -> Void) {
        #if os(Android)
        guard let activity = UIApplication.shared.androidActivity else { return }
        let key = "nexus.pick.image.\(UUID().uuidString)"
        let contract = ActivityResultContracts.GetContent()
        let registry: ActivityResultRegistry = activity.activityResultRegistry
        let launcher = registry.register(key, contract) { (uri: Uri?) in
            guard let uri else { return }
            guard let stream = activity.contentResolver.openInputStream(uri) else { return }
            let bitmap = BitmapFactory.decodeStream(stream)
            stream.close()
            guard let bitmap else { return }
            // Сразу перекодируем в JPEG: галерея может отдать PNG, WebP или
            // HEIC, а дескриптор обещает получателю image/jpeg.
            let out = java.io.ByteArrayOutputStream()
            guard bitmap.compress(Bitmap.CompressFormat.JPEG, 92, out) else { return }
            onPicked(Data(platformValue: out.toByteArray()))
        }
        launcher.launch("image/*")
        #endif
    }
}
