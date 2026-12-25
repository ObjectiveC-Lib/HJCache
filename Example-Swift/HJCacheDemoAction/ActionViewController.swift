//
//  ActionViewController.swift
//  HJCacheDemoAction
//
//  An action for the share sheet of any app. Does what the app has left for it, one after the other, until the app ends
//  it; closes itself then, or if there is nothing to do.
//

import UIKit

@objc(ActionViewController)
final class ActionViewController: UIViewController {
    private let label = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        label.numberOfLines = 0
        label.textAlignment = .center
        label.text = "HJCache: at work"
        label.frame = view.bounds.insetBy(dx: 20, dy: 20)
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(label)
        Task { await work() }
    }

    private func work() async {
        await Task.detached { Assignment.runAll(as: "action", seconds: 60) }.value
        label.text = "HJCache: done"
        try? await Task.sleep(for: .seconds(1))
        extensionContext?.completeRequest(returningItems: nil)
    }
}
