import Foundation
import PaperReaderKit
import WebKit

/// Local, bundled source-preserving Markdown editor. No CDN or paper-provided scripts.
enum HTMLNativeNoteEditorScript {
    static let source: String = {
        guard let url = Bundle.module.url(forResource: "editor", withExtension: "js", subdirectory: "NoteEditor.bundle")
        else { return "" }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }()
}

/// Keeps at most one empty browser engine warm. No paper bytes or website cache are persisted.
@MainActor
enum HTMLWebViewPool {
    private static var idle: WKWebView?

    static func prewarm() {
        guard idle == nil else { return }
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 820, height: 600), configuration: .nonPersistent())
        idle = view
        if let url = Bundle.module.url(forResource: "ReaderWarmup", withExtension: "html") {
            view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    static func take() -> WKWebView {
        let view = idle ?? WKWebView(frame: .zero, configuration: .nonPersistent())
        idle = nil
        view.stopLoading()
        return view
    }

    static func recycle(_ view: WKWebView) {
        view.configuration.userContentController.removeAllUserScripts()
        view.loadHTMLString("<!doctype html><title>PageWise</title>", baseURL: nil)
        idle = view
    }
}

enum WebCanvasSupport {
    static var noteBundleScript: String {
        HTMLNativeNoteEditorScript.source + HTMLNoteStyle.source + HTMLNotesScript.source
    }

    static func isValidHTMLTarget(_ target: String) -> Bool {
        target == "source" || target == "translation"
            || (target.hasPrefix("object:") && Int(target.dropFirst(7)).map { $0 >= 0 } == true)
    }

    @MainActor
    static func isAboutBlank(_ action: WKNavigationAction, otherOnly: Bool = false) -> Bool {
        (!otherOnly || action.navigationType == .other) && action.request.url?.absoluteString == "about:blank"
    }

    static func htmlDocument(
        lang: String? = "zh-Hans",
        viewport: String = "width=device-width,initial-scale=1",
        csp: String = "default-src 'none';style-src 'unsafe-inline';base-uri 'none';form-action 'none'",
        style: String,
        bodyClass: String = "",
        body: String
    ) -> String {
        let langAttr = lang.map { #" lang="\#($0)""# } ?? ""
        let classAttr = bodyClass.isEmpty ? "" : #" class="\#(bodyClass)""#
        return """
            <!doctype html><html\(langAttr)><head><meta charset="utf-8"><meta name="viewport" content="\(viewport)">\
            <meta http-equiv="Content-Security-Policy" content="\(csp)"><style>\(style)</style></head>\
            <body\(classAttr)>\(body)</body></html>
            """
    }
}

extension NoteAnchor {
    var jsDictionary: [String: Any] {
        ["key": key, "target": target, "text": text, "start": start, "end": end]
    }
}

@MainActor
extension WKWebViewConfiguration {
    static func nonPersistent(
        allowContentJS: Bool = false, dataStore: WKWebsiteDataStore = .nonPersistent()
    ) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        if !allowContentJS { config.defaultWebpagePreferences.allowsContentJavaScript = false }
        return config
    }
}

@MainActor
extension WKUserContentController {
    func installClient(handler: WKScriptMessageHandler, names: [String], scripts: [String]) {
        for name in names { add(handler, contentWorld: .defaultClient, name: name) }
        for source in scripts {
            addUserScript(
                WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        }
    }

    func removeClientHandlers(_ names: [String]) {
        for name in names { removeScriptMessageHandler(forName: name, contentWorld: .defaultClient) }
    }
}

@MainActor
extension WKWebView {
    func callClient(_ source: String, _ arguments: [String: Any] = [:]) {
        callAsyncJavaScript(source, arguments: arguments, in: nil, in: .defaultClient, completionHandler: nil)
    }
}
