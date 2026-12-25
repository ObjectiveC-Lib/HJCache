//
//  Scenario.swift
//  HJCacheDemo
//

import ExtensionFoundation
import Foundation
import Observation
import UIKit
import WidgetKit
@preconcurrency import HJCache

@available(iOS 26, *)
extension AppExtensionPoint {
    @Definition static var probe: AppExtensionPoint {
        Name("probe")
        UserInterface(false)
        Scope(restriction: .application)
    }
}

@available(iOS 26, *)
enum Scenario: String, CaseIterable, Identifiable {
    /// The app and the extension write at the same time to a directory that exists.
    case existing
    /// The same, and both create the directory.
    case new
    /// The app clears the cache again and again while the extension writes.
    case clear
    /// The extension counts a key up, the app reads it through an HJCommonCache: it never finds an old number.
    case follow
    /// The same with the image, video and resource caches, then the other way round; and a removal by the other process.
    case media
    /// SDWebImage in both, with one HJCommonCache as the cache: the app loads images, the extension has them; the extension
    /// replaces one again and again, the app never finds an old one; a removal by the other. Then the other way round.
    case sdwebimage
    /// The app observes keys that the extension changes: now and then, 3000 times in a row, and once more with the
    /// extension ending right after the last change.
    case observe
    /// The app is suspended while the extension changes a key that it observes. Send it to the background, and open it again.
    case suspended
    /// The extension is killed again and again while it changes a key: the app must not keep an old value.
    case killedWriting = "killed-writing"
    /// The extension is killed in its only change, again and again: the app must hear of it if it was stored.
    case killedOnce = "killed-once"
    /// The widget (it must be on the home screen) finds what the app stored, and the app hears of what the widget stores.
    /// Then the app, the extension and the widget write at the same time, and the widget counts while the app reads.
    case widget
    /// The same with the action: choose HJCache in the share sheet that opens.
    case action
    /// The app is suspended while the action, opened in another app, changes a key that it observes.
    case actionOutside = "action-outside"
    /// The app writes until it is killed. Send it to the background: is it killed (0xdead10cc)?
    case background
    /// The same, with the extension writing too.
    case backgroundBoth = "background-both"
    /// The same, and the app is killed while both write.
    case killed

    var isEndless: Bool { self == .background || self == .backgroundBoth || self == .killed }
    var id: String { rawValue }
}

@available(iOS 26, *)
@MainActor @Observable
final class Runner {
    static let shared = Runner()

    private(set) var lines: [String] = []
    private var process: AppExtensionProcess?
    private var connection: NSXPCConnection?
    private var interrupted = false
    @ObservationIgnored private let file = URL.documentsDirectory.appending(path: "appgroup.log")

    private func directory(_ run: String) -> String? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.navy.HJCacheSwift")?
            .appending(path: "HJCacheAppGroup-\(run)").path
    }

    private func log(_ run: String, _ text: String) {
        let line = "[\(run)] \(text)"
        lines.append(line)
        guard let data = (line + "\n").data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: file) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: file)
        }
    }

    func run(_ scenario: Scenario, run: String) async {
        guard let directory = directory(run) else { return log(run, "no App Group container: is the app signed with it?") }
        do {
            switch scenario {
            case .existing:
                _ = await inApp { sharedCache(directory)?.totalCount(); return "" }
                try await both(run, directory, app: .write, extension: .write)
            case .new: try await both(run, directory, app: .write, extension: .write)
            case .clear: try await both(run, directory, app: .clear, extension: .write)
            case .follow:
                let service = try await self.service(run)
                async let other = ask(service, .countUp, directory)
                async let own = inApp { Work.follow(directory) }
                for line in await [own, other] { log(run, line) }
            case .media:
                let service = try await self.service(run)
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                for (index, appReads) in [true, false].enumerated() {
                    let place = directory + "/\(index)"
                    try FileManager.default.createDirectory(atPath: place, withIntermediateDirectories: true)
                    async let other = ask(service, appReads ? .mediaCount : .mediaFollow, place)
                    async let own = inApp { (appReads ? Work.mediaFollow : .mediaCount).run(as: "app", directory: place) }
                    for line in await [own, other] { log(run, line) }
                    if appReads {
                        log(run, await ask(service, .mediaRemove, place))
                        log(run, await inApp { Work.mediaLeft.run(as: "app", directory: place) })
                    } else {
                        log(run, await inApp { Work.mediaRemove.run(as: "app", directory: place) })
                        log(run, await ask(service, .mediaLeft, place))
                    }
                }
            case .sdwebimage:
                let service = try await self.service(run)
                for (index, appFirst) in [true, false].enumerated() {
                    let place = directory + "/\(index)"
                    try FileManager.default.createDirectory(atPath: place, withIntermediateDirectories: true)
                    @Sendable func app(_ work: Work) async -> String { await inApp { work.run(as: "app", directory: place) } }
                    @Sendable func other(_ work: Work) async -> String { await ask(service, work, place) }
                    log(run, appFirst ? await app(.webLoad) : await other(.webLoad))
                    log(run, appFirst ? await other(.webLoadAgain) : await app(.webLoadAgain))
                    async let theirs = other(appFirst ? .webCount : .webFollow)
                    async let own = app(appFirst ? .webFollow : .webCount)
                    for line in await [own, theirs] { log(run, line) }
                    log(run, appFirst ? await other(.webRemove) : await app(.webRemove))
                    log(run, appFirst ? await app(.webLeft) : await other(.webLeft))
                }
            case .observe: try await observe(run, directory)
            case .suspended:
                let service = try await self.service(run)
                try await suspended(run, directory, seconds: 45) { await self.ask(service, .countSlowly, directory) }
            case .widget: try await widget(run, directory)
            case .action: try await action(run, directory)
            case .actionOutside:
                let assignment = try Assignment.give(Work.countSlowly.rawValue, directory)
                try await suspended(run, directory, seconds: 300) { await self.answer(assignment, seconds: 300) }
                Assignment.end()
            case .killedWriting: try await killedWriting(run, directory)
            case .killedOnce: try await killedOnce(run, directory)
            case .background:
                log(run, await inApp { writeAcknowledged(run, directory) })
                log(run, await inApp { Work.endless.run(as: "app", directory: directory) })
            case .backgroundBoth, .killed:
                log(run, await inApp { writeAcknowledged(run, directory) })
                try await both(run, directory, app: .endless, extension: .endless)
            }
        } catch {
            log(run, "error: \(error)")
        }
    }

    private func observe(_ run: String, _ directory: String) async throws {
        let service = try await self.service(run)
        guard let cache = sharedCommonCache(directory) else { return log(run, "app: the cache cannot be created") }
        var delays: [Double] = [], calls = 0, last = 0
        let observation = cache.diskCache.observeKeys(["tick", "counter"]) { keys in
            if keys.contains("tick"), let time = cache.object(forKey: "tick") as? NSNumber { delays.append(Work.now() - time.doubleValue) }
            guard keys.contains("counter") else { return }
            calls += 1
            last = (cache.object(forKey: "counter") as? NSNumber)?.intValue ?? 0
        }
        log(run, await ask(service, .tick, directory))
        try await Task.sleep(for: .milliseconds(300))
        delays.sort()
        let ms = delays.map { String(format: "%.1f", $0 * 1000) }
        log(run, "app: heard \(delays.count) of \(Work.ticks), after \(ms.isEmpty ? "-" : ms[ms.count / 2]) ms (median), \(ms.last ?? "-") ms (longest)")
        log(run, await ask(service, .countUp, directory))
        try await Task.sleep(for: .milliseconds(300))
        log(run, "app: heard of the counter \(calls) times, the last time it was \(last) of \(Work.steps)")
        (calls, last) = (0, 0)
        service.run(Work.countAndDie.rawValue, directory: directory) { _ in }
        try await Task.sleep(for: .seconds(4))
        log(run, "app: the extension ended; heard \(calls) times, the last time it was \(last) of \(Work.steps)")
        observation?.invalidate()
    }

    /// The app, the extension and one more process, which is told to by `assign`.
    private func three(_ run: String, _ directory: String, assign: (Work) throws -> Assignment) async throws {
        let service = try await self.service(run)
        _ = await ask(service, .write, directory + "-start")
        let writes = try assign(.write)
        guard let pid = await wait(for: .began, of: writes, seconds: 30) else { return log(run, "the third process did not begin") }
        async let other = ask(service, .write, directory)
        async let own = inApp { Work.write.run(as: "app", directory: directory) }
        log(run, "processes: app \(getpid()), and one more \(pid)")
        for line in await [own, other, answer(writes, seconds: 60)] { log(run, line) }
        let counts = try assign(.countUp)
        guard await wait(for: .began, of: counts, seconds: 30) != nil else { return log(run, "the third process did not begin to count") }
        async let read = inApp { Work.follow(directory) }
        for line in await [read, answer(counts, seconds: 60)] { log(run, line) }
    }

    private func widget(_ run: String, _ directory: String) async throws {
        defer { Assignment.end() }
        let center = WidgetCenter.shared
        guard try await !center.currentConfigurations().isEmpty else {
            return log(run, "app: there is no widget on the home screen: add HJCache there")
        }
        guard let cache = Shown.cache(directory) else { return log(run, "app: the cache cannot be created") }
        var seen = 0, delays: [Double] = [], missed = 0
        let observation = cache.diskCache.observeKeys([Shown.seen]) { _ in seen = number(cache.object(forKey: Shown.seen)) }
        let rounds = 40
        for round in 1...rounds {
            store(round, in: cache, forKey: Shown.number)
            _ = try Assignment.give(Assignment.show, directory)
            // The system may let the first refresh wait, after it had some already.
            if round == 1 { center.reloadTimelines(ofKind: "number") }
            let start = Work.now()
            while seen != round, Work.now() < start + (round == 1 ? 120 : 2) { try await Task.sleep(for: .milliseconds(1)) }
            if seen != round { missed += 1 } else if round > 1 { delays.append(Work.now() - start) }
            if round == 1, seen != 1 { return log(run, "app: the system did not refresh the widget") }
        }
        observation?.invalidate()
        delays.sort()
        log(run, "app: the widget did not find the new number, or the app not its answer, \(missed) of \(rounds) times; "
            + String(format: "there and back in %.1f ms (median), %.1f ms (longest)", (delays.isEmpty ? 0 : delays[delays.count / 2]) * 1000, (delays.last ?? 0) * 1000))
        try await three(run, directory) { try Assignment.give($0.rawValue, directory) }
    }

    private func action(_ run: String, _ directory: String) async throws {
        defer { Assignment.end() }
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard let root = scene?.keyWindow?.rootViewController else { return log(run, "app: there is no window") }
        Assignment.end()
        let sheet = UIActivityViewController(activityItems: ["HJCache"], applicationActivities: nil)
        let closed = AsyncStream<String> { continuation in
            sheet.completionWithItemsHandler = { type, _, _, _ in
                continuation.yield(type?.rawValue ?? "nothing")
                continuation.finish()
            }
        }
        var first = true
        try await three(run, directory) { work in
            let assignment = try Assignment.give(work.rawValue, directory)
            if first { root.present(sheet, animated: true) }
            first = false
            return assignment
        }
        Assignment.end()
        for await type in closed { log(run, "app: the share sheet closed after \(type)") }
    }

    private func wait(for stage: Assignment.Stage, of assignment: Assignment, seconds: Double) async -> String? {
        let end = Work.now() + seconds
        while Work.now() < end {
            if let text = assignment.take(stage) { return text }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    private func answer(_ assignment: Assignment, seconds: Double) async -> String {
        await wait(for: .answer, of: assignment, seconds: seconds) ?? "no answer to \(assignment.work)"
    }

    /// `change`: Work.countSlowly in another process.
    private func suspended(_ run: String, _ directory: String, seconds: Double, change: @escaping @MainActor () async -> String) async throws {
        guard let cache = sharedCommonCache(directory) else { return log(run, "app: the cache cannot be created") }
        _ = cache.object(forKey: "counter")
        var heard: [(time: Double, step: Int, foreground: Bool)] = []
        var inForeground = true
        // the longest time in which nothing ran here
        var before = Work.now(), gap = (start: 0.0, end: 0.0)
        // Does not read in the background until it was suspended: reading asks for time to run there.
        let observation = cache.diskCache.observeKeys(["counter"]) { _ in
            let step = inForeground || Work.now() - before > 2 ? (cache.object(forKey: "counter") as? NSNumber)?.intValue ?? 0 : -1
            heard.append((Work.now(), step, inForeground))
        }
        let center = NotificationCenter.default
        let tokens = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { inForeground = false }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { inForeground = true }
            },
        ]
        async let other = change()
        let end = before + seconds
        while before < end {
            try await Task.sleep(for: .milliseconds(20))
            let now = Work.now()
            if now - before > gap.end - gap.start { gap = (before, now) }
            before = now
            if gap.end - gap.start > 2, now - gap.end > 3 { break }
        }
        tokens.forEach(center.removeObserver)
        observation?.invalidate()
        let progress = ((try? String(contentsOf: Work.progressFile(directory), encoding: .utf8)) ?? "").split(separator: " ").compactMap { Double($0) }
        let lastWrite = progress.count == 2 ? progress[1] : 0
        let after = heard.filter { $0.time >= gap.start + 0.2 }
        log(run, String(format: "app: did not run for %.1f s; the last change (%.0f) was %.1f s after that began, %.1f s before it ended",
                        gap.end - gap.start, progress.first ?? 0, lastWrite - gap.start, gap.end - lastWrite))
        log(run, String(format: "app: heard %d times before, %d times after it; first %.1f ms after it ran again, last step %d of %d",
                        heard.count - after.count, after.count, ((after.first?.time ?? 0) - gap.end) * 1000, (cache.object(forKey: "counter") as? NSNumber)?.intValue ?? 0, Work.slowSteps)
            + "; read in the calls: \(after.map(\.step)), before the app was in the foreground: \(after.filter { !$0.foreground }.count)")
        try? FileManager.default.removeItem(at: Work.progressFile(directory))
        if lastWrite < gap.end { log(run, await other) }
    }

    private func killedWriting(_ run: String, _ directory: String) async throws {
        guard let cache = sharedCommonCache(directory) else { return log(run, "app: the cache cannot be created") }
        var heard = 0
        let observation = cache.diskCache.observeKeys(["counter"]) { _ in heard = (cache.object(forKey: "counter") as? NSNumber)?.intValue ?? 0 }
        var rounds = 0, uncounted = 0, stale = 0, unheard = 0, backwards = 0, last = 0
        let end = Work.now() + 60
        while Work.now() < end {
            let service = try await self.service(run)
            interrupted = false
            service.run(Work.countAndBeKilled.rawValue, directory: directory) { _ in }
            // keep the newest value in memory until the extension is gone
            let limit = Work.now() + 5
            while !interrupted, Work.now() < limit {
                readRepeatedly(cache)
                await Task.yield()
            }
            guard interrupted else { log(run, "app: the extension was not killed"); break }
            rounds += 1
            let stored = number(cache.diskCache.object(forKey: "counter"))
            if number(cache.object(forKey: "counter")) != stored { uncounted += 1 }
            store(rounds, in: cache, forKey: "own")
            if number(cache.object(forKey: "counter")) != stored { stale += 1 }
            if stored < last { backwards += 1 }
            last = stored
            try await Task.sleep(for: .milliseconds(150))
            if heard != stored { unheard += 1 }
        }
        observation?.invalidate()
        log(run, "app: extension killed \(rounds) times, counter at \(last); old value in memory \(uncounted) times, "
            + "after the next write \(stale) times; last change not heard of \(unheard) times; counter went back \(backwards) times")
    }

    private func killedOnce(_ run: String, _ directory: String) async throws {
        guard let cache = sharedCommonCache(directory) else { return log(run, "app: the cache cannot be created") }
        var calls = 0
        let observation = cache.diskCache.observeKeys(["counter"]) { _ in calls += 1 }
        var rounds = 0, stored = 0, unheard = 0, last = 0
        let end = Work.now() + 60
        while Work.now() < end {
            let service = try await self.service(run)
            calls = 0
            interrupted = false
            service.run(Work.countOnceAndBeKilled.rawValue, directory: directory) { _ in }
            let limit = Work.now() + 5
            while !interrupted, Work.now() < limit { try await Task.sleep(for: .milliseconds(5)) }
            guard interrupted else { log(run, "app: the extension was not killed"); break }
            try await Task.sleep(for: .milliseconds(120)) // nothing is read before
            let heard = calls > 0
            rounds += 1
            let now = number(cache.diskCache.object(forKey: "counter"))
            if now > last {
                stored += 1
                if !heard { unheard += 1 }
            }
            last = now
            try await Task.sleep(for: .milliseconds(20))
        }
        observation?.invalidate()
        log(run, "app: extension killed \(rounds) times, \(stored) times after its change was stored; not heard of \(unheard) times")
    }

    /// In a new process, after a scenario: what is left of it. Removes the directory.
    func check(_ scenario: Scenario, run: String) async {
        guard let directory = directory(run) else { return }
        Assignment.end()
        guard ![.follow, .media, .sdwebimage, .observe, .suspended, .killedWriting, .killedOnce, .actionOutside].contains(scenario) else {
            remove(directory)
            return
        }
        let names = scenario.isEndless ? ["acknowledged"] : ["app", "extension"] + ([.widget, .action].contains(scenario) ? [scenario.rawValue] : [])
        let count = scenario.isEndless ? UserDefaults.standard.integer(forKey: run) : Work.count
        log(run, await inApp {
            guard let cache = sharedCache(directory) else { return "check: the cache cannot be opened" }
            var parts: [String] = []
            for name in names {
                var missing = 0, wrong = 0
                for index in 0..<count {
                    autoreleasepool {
                        let key = "\(name)-\(index)"
                        guard let read = cache.object(forKey: key) as? NSData else { missing += 1; return }
                        if read != Work.value(key, index) { wrong += 1 }
                    }
                }
                parts.append("\(name) \(missing) missing, \(wrong) wrong of \(count)")
            }
            let writable = cache.storeObject(Work.value("after", 1), forKey: "after")
            return "check: \(parts.joined(separator: "; ")); writable: \(writable)"
        })
        UserDefaults.standard.removeObject(forKey: run)
        remove(directory)
    }

    /// The directory, and the files next to it whose names begin with its name.
    private func remove(_ directory: String) {
        let url = URL(filePath: directory), parent = url.deletingLastPathComponent()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        where name == url.lastPathComponent || name.hasPrefix(url.lastPathComponent + "-") {
            try? FileManager.default.removeItem(at: parent.appending(path: name))
        }
    }

    private func inApp(_ block: @escaping @Sendable () -> String) async -> String {
        await Task.detached(operation: block).value
    }

    private func both(_ run: String, _ directory: String, app: Work, extension theirs: Work) async throws {
        let service = try await self.service(run)
        // a first call, so the extension runs before the test starts
        _ = await ask(service, .write, directory + "-start")
        async let other = ask(service, theirs, directory)
        async let own = inApp { app.run(as: "app", directory: directory) }
        for line in await [own, other] { log(run, line) }
    }

    private func ask(_ service: WorkService, _ work: Work, _ directory: String) async -> String {
        await withCheckedContinuation { continuation in
            service.run(work.rawValue, directory: directory) { continuation.resume(returning: $0) }
        }
    }

    private func service(_ run: String) async throws -> WorkService {
        let monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .probe)
        for _ in 0..<50 where monitor.identities.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        guard let identity = monitor.identities.first else { throw CocoaError(.featureUnsupported) }
        let process = try await AppExtensionProcess(configuration: .init(appExtensionIdentity: identity, onInterruption: {
            Task { @MainActor in
                Runner.shared.interrupted = true
                if !run.contains("-killed-") { Runner.shared.log(run, "the extension was interrupted") }
            }
        }))
        let connection = try process.makeXPCConnection()
        connection.remoteObjectInterface = NSXPCInterface(with: WorkService.self)
        connection.resume()
        self.process = process
        self.connection = connection
        guard let service = connection.remoteObjectProxy as? WorkService else { throw CocoaError(.featureUnsupported) }
        return service
    }
}

// Not async, where Swift would take the asynchronous variants of the methods.
nonisolated private func number(_ object: Any?) -> Int { (object as? NSNumber)?.intValue ?? 0 }

nonisolated private func store(_ number: Int, in cache: HJCommonCache, forKey key: String) {
    _ = cache.storeObject(NSNumber(value: number), forKey: key)
}

nonisolated private func readRepeatedly(_ cache: HJCommonCache) {
    for _ in 0..<200 { autoreleasepool { _ = cache.object(forKey: "counter") } }
}

/// Goes on in the background, and counts what the cache has acknowledged: `check` looks for all of it.
@available(iOS 26, *)
nonisolated private func writeAcknowledged(_ run: String, _ directory: String) -> String {
    guard let cache = sharedCache(directory) else { return "app: the cache cannot be created" }
    Thread.detachNewThread {
        var index = 0
        while true {
            autoreleasepool {
                let key = "acknowledged-\(index)"
                if cache.storeObject(Work.value(key, index), forKey: key) {
                    index += 1
                    UserDefaults.standard.set(index, forKey: run)
                }
            }
            usleep(2_000)
        }
    }
    return "app: writes, and counts what is stored"
}
