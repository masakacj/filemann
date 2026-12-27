import SwiftUI
import UIKit

/// Native share extension. iOS only supplies these providers for the lifetime
/// of this request. The extension never needs access to the Photos library.
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let items = (extensionContext?.inputItems ?? []).compactMap { $0 as? NSExtensionItem }
        let model = ShareImportModel(items: items) { [weak self] completed in
            guard let self else { return }
            if completed {
                extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
            } else {
                extensionContext?.cancelRequest(withError: NSError(
                    domain: "FileMannShare", code: NSUserCancelledError
                ))
            }
        }
        preferredContentSize = CGSize(width: 390, height: 610)
        let host = UIHostingController(rootView: ShareImportView(model: model))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
    }
}
