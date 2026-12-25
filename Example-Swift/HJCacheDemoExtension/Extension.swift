//
//  Extension.swift
//  HJCacheDemoExtension
//
//  Runs what the app asks for, in the process of the extension.
//

import ExtensionFoundation
import Foundation

final class Service: NSObject, WorkService {
    func run(_ work: String, directory: String, reply: @escaping @Sendable (String) -> Void) {
        DispatchQueue.global().async {
            reply(Work(rawValue: work)?.run(as: "extension", directory: directory) ?? "extension: unknown work \(work)")
        }
    }
}

@main
struct CacheExtension: AppExtension {
    @AppExtensionPoint.Bind var extensionPoint: AppExtensionPoint {
        AppExtensionPoint.Identifier(host: "navy.HJCacheSwift", name: "probe")
    }

    var configuration: some AppExtensionConfiguration {
        ConnectionHandler { connection in
            connection.exportedInterface = NSXPCInterface(with: WorkService.self)
            connection.exportedObject = Service()
            connection.resume()
            return true
        }
    }
}
