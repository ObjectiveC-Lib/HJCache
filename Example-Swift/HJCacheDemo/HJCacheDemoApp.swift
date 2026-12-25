//
//  HJCacheDemoApp.swift
//  HJCacheDemo
//
//  Created by navy on 12/7/26.
//

import SwiftUI

@main
struct HJCacheDemoApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView().task { AppGroupLauncher.runTest() }
        }
    }
}
