//
//  NexusPaths.swift
//  Nexus
//
//  Одно место, где решается, куда писать локальное состояние. На iOS это
//  Application Support; на Android `FileManager` из swift-corelibs может
//  вернуть пустой список для этого каталога, и тогда приложение падало бы на
//  индексации. Поэтому здесь есть предсказуемый запасной путь, а не `[0]`.
//

import Foundation

enum NexusPaths {
    /// Каталог приложения для состояния MLS и служебных файлов. Создаётся при
    /// первом обращении.
    static func appDirectory() throws -> URL {
        let manager = FileManager.default
        var base = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        if base == nil {
            base = manager.urls(for: .documentDirectory, in: .userDomainMask).first
        }
        let root = base ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let directory = root.appendingPathComponent("nexus", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Каталог без создания: для путей, которые только читаются.
    static func appDirectoryIfExists() -> URL? {
        (try? appDirectory())
    }
}
