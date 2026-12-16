//
//  AndroidInlineVideo.swift
//  NexusAndroid
//
//  Тонкая обёртка над Kotlin-оверлеем `InlineVideoOverlay`: настоящий
//  TextureView+MediaPlayer поверх пузыря в той же Activity, без новой
//  Activity/модального окна. SwiftUI передаёт координаты пузыря (dp), а
//  Kotlin переводит их в пиксели и держит круговую маску.
//
//  Вызовы AnyDynamicObject не проверяются компилятором; поэтому все они
//  собраны в одном месте. Ошибка/недоступность возвращает false/idle, а
//  SwiftUI-пузырь остаётся статичной миниатюрой.
//

import Foundation
#if os(Android)
import SkipFuse
#endif

enum AndroidInlineVideo {
    #if os(Android)
    private static let overlay: AnyDynamicObject? =
        try? AnyDynamicObject(forStaticsOfClassName: "nexus.android.InlineVideoOverlay")
    #endif

    static func show(id: String, path: String,
                     x: Double, y: Double,
                     width: Double, height: Double,
                     scale: Double = 1.08) -> Bool {
        #if os(Android)
        guard let overlay else { return false }
        let ok: Bool? = try? overlay.show(id, path, x, y, width, height, scale)
        return ok ?? false
        #else
        return false
        #endif
    }

    static func move(id: String, x: Double, y: Double,
                     width: Double, height: Double) -> Bool {
        #if os(Android)
        guard let overlay else { return false }
        let ok: Bool? = try? overlay.move(id, x, y, width, height)
        return ok ?? false
        #else
        return false
        #endif
    }

    static func toggle(id: String) -> Bool {
        #if os(Android)
        guard let overlay else { return false }
        let ok: Bool? = try? overlay.toggle(id)
        return ok ?? false
        #else
        return false
        #endif
    }

    static func hide(id: String) -> Bool {
        #if os(Android)
        guard let overlay else { return false }
        let ok: Bool? = try? overlay.hide(id)
        return ok ?? false
        #else
        return false
        #endif
    }

    @discardableResult
    static func hideAll() -> Bool {
        #if os(Android)
        guard let overlay else { return false }
        let ok: Bool? = try? overlay.hideAll()
        return ok ?? false
        #else
        return false
        #endif
    }

    static func status(id: String) -> NXVideoNoteState {
        #if os(Android)
        guard let overlay else { return .idle }
        let value: String? = try? overlay.status(id)
        return NXVideoNoteState(bridgeStatus: value ?? "idle")
        #else
        return .idle
        #endif
    }
}
