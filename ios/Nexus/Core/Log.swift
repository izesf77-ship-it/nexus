//
//  Log.swift
//  NEXUS
//
//  Одна точка для диагностики. Сюда не попадают ни шифротекст, ни ключи —
//  поэтому сообщения формулируются так, чтобы их можно было показать в
//  системном логе, не думая о содержимом переписки.
//

import Foundation

enum NexusLog {
    static func error(_ message: String) {
        #if canImport(Darwin)
        NSLog("[NEXUS] %@", message)
        #else
        // На Android NSLog нет, а stdout виден в `adb logcat`.
        print("[NEXUS] \(message)")
        #endif
    }
}
