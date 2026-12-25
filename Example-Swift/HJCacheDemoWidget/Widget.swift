//
//  Widget.swift
//  HJCacheDemoWidget
//
//  Shows a number from the cache that the app changes, and does what the app has left for it. The system decides when
//  it runs: WidgetCenter.reloadTimelines asks for it, and the first of several requests is followed at once.
//

import SwiftUI
import WidgetKit

struct NumberEntry: TimelineEntry {
    let date: Date
    let number: Int?
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> NumberEntry { NumberEntry(date: .now, number: nil) }

    func getSnapshot(in context: Context, completion: @escaping (NumberEntry) -> Void) { completion(placeholder(in: context)) }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NumberEntry>) -> Void) {
        nonisolated(unsafe) let completion = completion
        DispatchQueue.global().async {
            Assignment.runAll(as: "widget", seconds: 20)
            completion(Timeline(entries: [NumberEntry(date: .now, number: Shown.last)], policy: .never))
        }
    }
}

@main
struct NumberWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "number", provider: Provider()) { entry in
            VStack {
                Text("HJCache").font(.caption)
                Text(entry.number.map { "\($0)" } ?? "-").font(.largeTitle)
            }
            .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("HJCache")
        .description("A number from the cache in the App Group.")
        .supportedFamilies([.systemSmall])
    }
}
