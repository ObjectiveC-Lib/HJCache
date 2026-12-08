//
//  ExamplePage.swift
//  HJCacheDemo
//
//  Shared UI of the examples: a short description, a row of actions and a log of what each action did.
//

import SwiftUI
import Observation

/// What an example prints. HJCache calls back on its own queues: `post` hops to the main actor.
@MainActor @Observable
final class ExampleLog {
    private(set) var lines: [String] = []
    var image: UIImage?

    func add(_ line: String) {
        lines.append(line)
    }

    func clear() {
        lines.removeAll()
        image = nil
    }

    /// Callable from any thread (completion blocks of HJCache run on background queues).
    nonisolated func post(_ line: String) {
        Task { @MainActor in self.add(line) }
    }

    nonisolated func post(image: UIImage?) {
        Task { @MainActor in self.image = image }
    }
}

struct ExampleAction: Identifiable {
    let id = UUID()
    let title: String
    let run: () -> Void
}

struct ExamplePage: View {
    let title: String
    let summary: String
    let actions: [ExampleAction]
    let log: ExampleLog

    var body: some View {
        List {
            Section {
                Text(summary).font(.callout).foregroundStyle(.secondary)
            }
            Section("操作") {
                ForEach(actions) { action in
                    Button(action.title, action: action.run)
                }
                Button("清空日志", role: .destructive) { log.clear() }
            }
            if let image = log.image {
                Section("图片") {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 200)
                    Text("\(Int(image.size.width * image.scale)) × \(Int(image.size.height * image.scale)) 像素")
                        .font(.caption)
                }
            }
            Section("日志") {
                ForEach(Array(log.lines.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.system(.footnote, design: .monospaced))
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Caches/HJCacheDemo/<name>: every example has its own directory.
func examplePath(_ name: String) -> String {
    let caches = NSSearchPathForDirectoriesInDomains(.cachesDirectory, .userDomainMask, true)[0]
    return (caches as NSString).appendingPathComponent("HJCacheDemo/\(name)")
}

/// A test picture: a gradient with a label, drawn at `size` points (scale 1).
func makeSampleImage(size: CGSize, text: String) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    return UIGraphicsImageRenderer(size: size, format: format).image { context in
        let colors = [UIColor.systemTeal.cgColor, UIColor.systemIndigo.cgColor] as CFArray
        let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: nil)!
        context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.boldSystemFont(ofSize: size.width / 10),
            .foregroundColor: UIColor.white,
        ]
        (text as NSString).draw(at: CGPoint(x: size.width / 12, y: size.height / 2 - size.width / 16), withAttributes: attributes)
    }
}

func formatBytes(_ bytes: some BinaryInteger) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .memory
    formatter.allowsNonnumericFormatting = false // "0 bytes", not "Zero KB"
    return formatter.string(fromByteCount: Int64(bytes))
}
