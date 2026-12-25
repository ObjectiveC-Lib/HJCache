//
//  AppGroupExample.swift
//  HJCacheDemo
//
//  A cache in an App Group container, used by the app and its extensions. This shows whether each finds what the others
//  have written, and whether the app survives being suspended while it writes. Example shows the same page.
//  Scripts/test-on-device.sh runs it all on an iPhone: HJ_SCENARIO=<scenario>, HJ_RUN=<name of the run>, HJ_CHECK=1 to
//  check.
//

import SwiftUI

@available(iOS 26, *)
struct AppGroupExample: View {
    /// The last run, to be checked (after a restart of the app for the background ones).
    @AppStorage("lastRun") private var lastRun = ""
    @AppStorage("lastScenario") private var lastScenario = ""

    var body: some View {
        List {
            Section {
                Text("App、自定义扩展、小组件和操作扩展用多进程模式同时读写 App Group 容器里的同一个缓存目录。各场景的内容和预期见 docs/APP-GROUP.md。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("场景") {
                ForEach(Scenario.allCases) { scenario in
                    Button(scenario.rawValue) {
                        lastRun = "manual-\(Int(Date.now.timeIntervalSince1970))"
                        lastScenario = scenario.rawValue
                        Task { await Runner.shared.run(scenario, run: lastRun) }
                    }
                }
                Button("检查上一次的结果") {
                    guard let scenario = Scenario(rawValue: lastScenario) else { return }
                    Task { await Runner.shared.check(scenario, run: lastRun) }
                }
            }
            Section("日志") {
                ForEach(Array(Runner.shared.lines.enumerated()), id: \.offset) { Text($0.element).font(.caption.monospaced()) }
            }
        }
        .navigationTitle("App Group")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// For both apps. Public: Objective-C finds it in HJCacheDemo-Swift.h.
@available(iOS 26, *)
@MainActor @objc(HJAppGroupExample)
public final class AppGroupLauncher: NSObject {
    /// Whether test-on-device.sh has started the app.
    @objc public static var isTesting: Bool { ProcessInfo.processInfo.environment["HJ_SCENARIO"] != nil }

    /// Runs what test-on-device.sh asks for.
    @objc public static func runTest() {
        let environment = ProcessInfo.processInfo.environment
        guard let scenario = environment["HJ_SCENARIO"].flatMap(Scenario.init), let run = environment["HJ_RUN"] else { return }
        Task {
            if environment["HJ_CHECK"] != nil { await Runner.shared.check(scenario, run: run) }
            else { await Runner.shared.run(scenario, run: run) }
        }
    }

    @objc public static func viewController() -> UIViewController { UIHostingController(rootView: AppGroupExample()) }
}
