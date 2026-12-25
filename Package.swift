// swift-tools-version:5.5
//
//  Package.swift
//  HJCache
//
//  Products
//  --------
//  HJCache          Core: HJMemoryCache / HJDiskCache / HJKVStorage / HJCommonCache
//  HJCacheDefault   Core + HJImageCache / HJVideoCache / HJResourceCache
//  HJCacheSDBridge  Core + SDWebImage bridge (HJCommonCache as an SDImageCache)
//
//  The CocoaPods layout (HJCache/Core, HJCache/Default, HJCache/SDBridge) is kept as is,
//  so HJCache.podspec and this manifest share the same sources.
//
import PackageDescription

let package = Package(
    name: "HJCache",
    platforms: [
        .iOS(.v15)
    ],
    products: [
        .library(name: "HJCache", targets: ["HJCache"]),
        .library(name: "HJCacheDefault", targets: ["HJCacheDefault"]),
        .library(name: "HJCacheSDBridge", targets: ["HJCacheSDBridge"]),
    ],
    dependencies: [
        .package(url: "https://github.com/SDWebImage/SDWebImage.git", from: "5.4.0"),
    ],
    targets: [
        // Core
        .target(
            name: "HJCache",
            path: "HJCache/Core",
            resources: [.copy("PrivacyInfo.xcprivacy")],
            publicHeadersPath: ".",
            // private headers (e.g. HJMemoryCache+Private.h): outside the public headers, found by file name
            cSettings: [.headerSearchPath("../PrivateHeaders")],
            linkerSettings: [
                .linkedFramework("UIKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        // Image / video cache
        .target(
            name: "HJCacheDefault",
            dependencies: ["HJCache"],
            path: "HJCache/Default",
            resources: [.copy("PrivacyInfo.xcprivacy")],
            publicHeadersPath: ".",
            linkerSettings: [
                .linkedFramework("UIKit"),
                .linkedFramework("Photos"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers"),
            ]
        ),
        // SDWebImage bridge
        .target(
            name: "HJCacheSDBridge",
            dependencies: [
                "HJCache",
                .product(name: "SDWebImage", package: "SDWebImage"),
            ],
            path: "HJCache/SDBridge",
            publicHeadersPath: "."
        ),
    ]
)
