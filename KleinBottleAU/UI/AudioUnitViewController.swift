//
//  AudioUnitViewController.swift
//  KleinBottleAU
//
//  AUM asks this class to create the plugin (createAudioUnit) and to show its interface.
//

import CoreAudioKit
import SwiftUI
import UIKit

@MainActor
public class AudioUnitViewController: AUViewController, AUAudioUnitFactory {
    private var audioUnit: KleinCoreAU?
    private var model: KleinPluginModel?
    private var hosting: UIHostingController<KleinPluginView>?

    public override func viewDidLoad() {
        super.viewDidLoad()
        preferredContentSize = CGSize(width: 960, height: 680)
        showControls()
    }

    nonisolated public func createAudioUnit(with componentDescription: AudioComponentDescription) throws -> AUAudioUnit {
        let au = try KleinCoreAU(componentDescription: componentDescription, options: [])
        Task { @MainActor in
            self.audioUnit = au
            // The model owns the effect chains, so it exists even while the window is closed.
            let model = KleinPluginModel(au: au)
            model.openFallback = { [weak controller = self] url, done in
                guard let controller else { done(false); return }
                controller.openApp(url, done: done)
            }
            self.model = model
            if self.isViewLoaded { self.showControls() }
        }
        return au
    }

    // MARK: Opening the Klein Bottle app from inside AUM
    // Apple doesn't officially let a plugin open an app, so these are known workarounds.

    /// Workaround 2: the extension context. Workaround 3: find the app object in the
    /// responder chain and ask it to open the link (the version that still works after iOS 18).
    private func openApp(_ url: URL, done: @escaping (Bool) -> Void) {
        if let context = extensionContext {
            context.open(url) { ok in
                Task { @MainActor in
                    done(ok || self.openViaResponderChain(url))
                }
            }
        } else {
            done(openViaResponderChain(url))
        }
    }

    private func openViaResponderChain(_ url: URL) -> Bool {
        let modern = NSSelectorFromString("openURL:options:completionHandler:")
        let legacy = NSSelectorFromString("openURL:")
        var responder: UIResponder? = self
        while let r = responder {
            if r.responds(to: modern), let imp = r.method(for: modern) {
                typealias OpenFn = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                unsafeBitCast(imp, to: OpenFn.self)(r, modern, url as NSURL, NSDictionary(), nil)
                return true
            }
            if r.responds(to: legacy) {
                _ = r.perform(legacy, with: url)
                return true
            }
            responder = r.next
        }
        return false
    }

    private func showControls() {
        guard hosting == nil, let model else { return }
        let host = UIHostingController(rootView: KleinPluginView(model: model))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        hosting = host
    }
}
