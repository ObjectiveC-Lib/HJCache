//
//  Assignment.swift
//  HJCacheDemo
//
//  Work for an extension that the app cannot call: the system runs a widget, and the user opens an action. The app
//  leaves an assignment in the container, the extension looks for it whenever it runs, and answers with a file. It goes
//  on until the app ends it: the system refreshes a widget only now and then, so all is done in one refresh.
//

import Foundation
import os
@preconcurrency import HJCache

@available(iOS 26, *)
nonisolated struct Assignment: Codable {
    /// A new one for every assignment. An extension does each once.
    var id: String
    var work: String
    var directory: String

    static let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.navy.HJCacheSwift")
    private static var file: URL? { container?.appending(path: "HJCacheAppGroup-assignment") }

    static var current: Assignment? {
        file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(Assignment.self, from: $0) }
    }

    static func give(_ work: String, _ directory: String) throws -> Assignment {
        let assignment = Assignment(id: UUID().uuidString, work: work, directory: directory)
        guard let file else { throw CocoaError(.fileNoSuchFile) }
        try JSONEncoder().encode(assignment).write(to: file, options: .atomic)
        return assignment
    }

    static func end() { if let file { try? FileManager.default.removeItem(at: file) } }

    enum Stage: String { case began, answer }

    private func file(_ stage: Stage) -> URL { URL(filePath: "\(directory)-\(stage.rawValue)-\(id)") }

    func write(_ stage: Stage, _ text: String) { try? Data(text.utf8).write(to: file(stage), options: .atomic) }

    /// Removes it.
    func take(_ stage: Stage) -> String? {
        guard let text = try? String(contentsOf: file(stage), encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: file(stage))
        return text
    }

    /// Does the work, and answers with the result and the memory that the process uses.
    private func run(as name: String) {
        if work == Assignment.show { return Shown.update(directory) }
        write(.began, "\(getpid())")
        let answer = Work(rawValue: work)?.run(as: name, directory: directory) ?? "\(name): unknown work \(work)"
        write(.answer, answer + "; " + Assignment.memory())
    }

    /// See Shown.update.
    static let show = "show"

    /// Does one assignment after the other until there is none, for at most `seconds` (or what the last one takes).
    static func runAll(as name: String, seconds: Double) {
        var last = ""
        let end = Work.now() + seconds
        while let assignment = current, Work.now() < end {
            if assignment.id != last {
                last = assignment.id
                assignment.run(as: name)
                // the app does not run while the action is open in another one, and cannot end it
                if assignment.work == Work.countSlowly.rawValue { return }
            }
            usleep(2_000)
        }
    }

    static func memory() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        let mb = 1024.0 * 1024
        return String(format: "%.1f MB of memory, at most %.1f, %.1f left", Double(info.phys_footprint) / mb,
                      Double(info.ledger_phys_footprint_peak) / mb, Double(os_proc_available_memory()) / mb)
    }
}

/// A cache that stays open as long as the process, with what it has in memory: `number` is changed by the app, and
/// `seen` is what the extension found.
@available(iOS 26, *)
nonisolated enum Shown {
    static let number = "shown", seen = "seen"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var open: (directory: String, cache: HJCommonCache)?

    static func cache(_ directory: String) -> HJCommonCache? {
        lock.withLock {
            if let open, open.directory == directory { return open.cache }
            guard let cache = sharedCommonCache(directory) else { return nil }
            open = (directory, cache)
            return cache
        }
    }

    /// In the extension: reads the number, and stores it under the other key.
    static func update(_ directory: String) {
        guard let cache = cache(directory) else { return }
        last = (cache.object(forKey: number) as? NSNumber)?.intValue ?? 0
        _ = cache.storeObject(NSNumber(value: last), forKey: seen)
    }

    /// The number that `update` found.
    nonisolated(unsafe) private(set) static var last = 0
}
