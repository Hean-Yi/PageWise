import PaperReaderKit
import SwiftUI
import WebKit

/// Permit native text only when Marked would produce a single, unformatted paragraph.
enum AssistantAnswerPresentation {
    private static let markup = CharacterSet(charactersIn: "\n\r\t`*_~$\\[]<>#|&")

    static func usesNativeText(_ text: String) -> Bool {
        guard let first = text.first else { return true }
        guard !first.isWhitespace, !"-+=".contains(first), text.rangeOfCharacter(from: markup) == nil else {
            return false
        }
        return !(first.isNumber && text.firstMatch(of: /^\d{1,9}[.)]/) != nil)
    }
}

struct AssistantAnswerMeasurement {
    let width: CGFloat
    let height: CGFloat
    let fontSize: CGFloat

    func fits(width proposed: CGFloat?, fontSize: CGFloat) -> Bool {
        proposed.map { abs(width - $0) < 0.5 && self.fontSize == fontSize } ?? false
    }
}

struct AssistantAnswerLayout: Layout {
    let height: CGFloat?
    let restored: AssistantAnswerMeasurement?
    let fontSize: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 0
        if let height { return CGSize(width: width, height: height) }
        if let restored, restored.fits(width: proposal.width, fontSize: fontSize) {
            return CGSize(width: width, height: restored.height)
        }
        return subviews.first?.sizeThatFits(proposal) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for view in subviews { view.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
    }
}

/// Keep the last compiled output for retired rows and up to two warm pages for scroll reversal.
@MainActor enum AssistantPageCache {
    struct Snapshot {
        let request: AssistantMarkdownCanvas.Request
        let answer: RenderedAssistantAnswer
        let measurement: AssistantAnswerMeasurement?
    }
    struct Page {
        let view: WKWebView
        let displayed: AssistantMarkdownCanvas.Request
        let measurement: AssistantAnswerMeasurement?
    }

    private static var snapshots: [Snapshot] = []
    private static var idle: [Page] = []

    static func snapshot(for request: AssistantMarkdownCanvas.Request) -> Snapshot? {
        snapshots.last { $0.request == request }
    }

    static func take(for request: AssistantMarkdownCanvas.Request) -> Page? {
        if let match = idle.lastIndex(where: { $0.displayed == request }) { return idle.remove(at: match) }
        return idle.popLast()
    }

    static func retire(_ view: WKWebView, snapshot: Snapshot) {
        guard snapshot.answer.html.utf8.count + snapshot.request.markdown.utf8.count <= 256 * 1024 else { return }
        snapshots.removeAll { $0.request == snapshot.request }
        if snapshots.count == 16 { snapshots.removeFirst() }
        snapshots.append(snapshot)
        if idle.count == 2 { idle.removeFirst() }
        idle.append(Page(view: view, displayed: snapshot.request, measurement: snapshot.measurement))
    }
}

/// Both sidebar conversations use the same local Markdown and MathML compiler as reading notes.
struct AssistantMarkdownText: View {
    let markdown: String
    var citationIDs: Set<String> = []
    var onCitations: ([String]) -> Void = { _ in }
    var onCitation: (String) -> Void = { _ in }
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .callout) private var fontSize: CGFloat = 13
    @State private var height: CGFloat?

    var body: some View {
        if AssistantAnswerPresentation.usesNativeText(markdown) {
            plainText.lineSpacing(3).frame(maxWidth: .infinity, alignment: .leading).onAppear { onCitations([]) }
        } else {
            let request = AssistantMarkdownCanvas.Request(markdown: markdown, ids: citationIDs)
            AssistantAnswerLayout(
                height: height,
                restored: height == nil ? AssistantPageCache.snapshot(for: request)?.measurement : nil,
                fontSize: fontSize
            ) {
                if height == nil { plainText }
                AssistantMarkdownCanvas(
                    request: request, fontSize: fontSize, dark: colorScheme == .dark,
                    onHeight: { if height != $0 { height = $0 } }, onCitations: onCitations, onCitation: onCitation
                )
                .opacity(height == nil ? 0 : 1)
            }
            .clipped().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var plainText: some View {
        Text(verbatim: markdown).font(.system(size: fontSize)).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor struct AssistantMarkdownCanvas {
    struct Request: Equatable {
        let markdown: String
        let ids: Set<String>
    }
    let request: Request
    let fontSize: CGFloat
    let dark: Bool
    let onHeight: (CGFloat) -> Void
    let onCitations: ([String]) -> Void
    let onCitation: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private static let renderer = NoteMarkdownRenderer()
        private static let dataStore = WKWebsiteDataStore.nonPersistent()
        private var parent: AssistantMarkdownCanvas
        private weak var view: WKWebView?
        private var ready = false
        private var task: Task<Void, Never>?
        private var displayed: Request?
        private var answer: RenderedAssistantAnswer?
        private var measurement: AssistantAnswerMeasurement?
        private var installing = false
        private var reloaded = false
        private var resetSelection = false

        init(_ parent: AssistantMarkdownCanvas) { self.parent = parent }

        func makeView() -> WKWebView {
            if let page = AssistantPageCache.take(for: parent.request) {
                let view = page.view
                self.view = view
                view.navigationDelegate = self
                view.configuration.userContentController.installClient(handler: self, names: ["answer"], scripts: [])
                ready = true
                view.alphaValue = 0
                if page.displayed == parent.request, let cached = AssistantPageCache.snapshot(for: page.displayed) {
                    displayed = page.displayed
                    answer = cached.answer
                    measurement = page.measurement
                } else {
                    resetSelection = true
                }
                Task { @MainActor [weak self] in
                    guard let self, ready else { return }
                    applyStyle()
                    if displayed == parent.request, let answer {
                        do {
                            _ = try await view.callAsyncJavaScript(
                                "window.reportAnswerSize(true);", arguments: [:], in: nil, contentWorld: .defaultClient)
                        } catch {
                            if ready { reloadDocument(view) }
                            return
                        }
                        guard ready, displayed == parent.request else { return }
                        parent.onCitations(answer.citations)
                        view.alphaValue = 1
                    }
                    renderPending()
                }
                return view
            }
            let config = WKWebViewConfiguration.nonPersistent(dataStore: Self.dataStore)
            config.userContentController.installClient(
                handler: self, names: ["answer"], scripts: [AssistantMarkdownCanvas.script])
            let view = SidebarAnswerWebView(frame: .zero, configuration: config)
            self.view = view
            view.navigationDelegate = self
            view.underPageBackgroundColor = .clear
            view.loadHTMLString(AssistantMarkdownCanvas.document, baseURL: nil)
            return view
        }

        func update(_ parent: AssistantMarkdownCanvas) {
            let restyle = self.parent.dark != parent.dark || self.parent.fontSize != parent.fontSize
            self.parent = parent
            if ready && restyle { applyStyle() }
            renderPending()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            applyStyle()
            renderPending()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { reloadDocument(webView) }

        private func reloadDocument(_ webView: WKWebView) {
            ready = false
            task?.cancel()
            task = nil
            displayed = nil
            answer = nil
            installing = false
            webView.loadHTMLString(AssistantMarkdownCanvas.document, baseURL: nil)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async
            -> WKNavigationActionPolicy
        {
            WebCanvasSupport.isAboutBlank(navigationAction, otherOnly: true) ? .allow : .cancel
        }

        func userContentController(
            _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
        ) {
            guard ready, message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
            if displayed != nil || installing, let height = body["height"] as? Double, height.isFinite, height > 0,
                let width = body["width"] as? Double, width.isFinite, width > 0,
                let size = body["fontSize"] as? Double, abs(size - parent.fontSize) < 0.02
            {
                measurement = .init(width: width, height: ceil(height), fontSize: parent.fontSize)
                parent.onHeight(ceil(height))
            } else if displayed == parent.request, let id = body["citation"] as? String, parent.request.ids.contains(id)
            {
                parent.onCitation(id)
            }
        }

        private func applyStyle() {
            view?.callClient(
                "document.documentElement.style.colorScheme=scheme;document.body.style.fontSize=size+'px';",
                ["scheme": parent.dark ? "dark" : "light", "size": parent.fontSize])
        }

        private func renderPending() {
            guard ready, task == nil, displayed != parent.request else { return }
            task = Task { [weak self] in
                guard let self else { return }
                while !Task.isCancelled, ready, displayed != parent.request, let view {
                    let request = parent.request
                    let result: RenderedAssistantAnswer?
                    if let cached = AssistantPageCache.snapshot(for: request) {
                        result = cached.answer
                    } else {
                        result = try? await Self.renderer.renderAssistant(request.markdown, citationIDs: request.ids)
                    }
                    guard !Task.isCancelled else { return }
                    installing = true
                    do {
                        _ = try await view.callAsyncJavaScript(
                            "window.replaceAnswer(html, plain, reset);",
                            arguments: [
                                "html": result?.html ?? "", "plain": result == nil ? request.markdown : "",
                                "reset": resetSelection,
                            ], in: nil, contentWorld: .defaultClient)
                    } catch {
                        installing = false
                        if !Task.isCancelled, !reloaded {
                            reloaded = true
                            reloadDocument(view)
                        }
                        break
                    }
                    if Task.isCancelled { return }
                    installing = false
                    displayed = request
                    reloaded = false
                    resetSelection = false
                    answer = result
                    view.alphaValue = 1
                    parent.onCitations(result?.citations ?? [])
                    try? await Task.sleep(for: .milliseconds(125))
                }
                if !Task.isCancelled { task = nil }
            }
        }

        func stop() {
            let mayRetire = ready && !installing
            ready = false
            task?.cancel()
            task = nil
            view?.configuration.userContentController.removeClientHandlers(["answer"])
            view?.navigationDelegate = nil
            if mayRetire, let view, let displayed, let answer {
                AssistantPageCache.retire(
                    view, snapshot: .init(request: displayed, answer: answer, measurement: measurement))
            }
            self.view = nil
        }
    }

    private static let document = WebCanvasSupport.htmlDocument(
        lang: nil,
        style: """
            :root{color-scheme:light dark}*{box-sizing:border-box}
            body{margin:0;background:light-dark(#f9f8f3,#23221e);color:light-dark(#292822,#f0eee7);
            font:13px/1.55 -apple-system,system-ui,sans-serif;overflow-wrap:anywhere}
            main{display:flow-root;min-width:0}main>:first-child{margin-top:0}main>:last-child{margin-bottom:0}
            p,ul,ol,blockquote,pre,table,hr{margin:.65em 0}h1,h2,h3,h4,h5,h6{line-height:1.3;margin:.85em 0 .4em}
            h1{font-size:1.4em}h2{font-size:1.24em}h3{font-size:1.1em}h4,h5,h6{font-size:1em}
            li>p{margin:.2em 0}ul,ol{padding-inline-start:1.6em}li+li{margin-top:.22em}
            code{font:.93em ui-monospace,monospace;background:light-dark(#ede8dd,#35322b);border-radius:.2em;padding:0 .2em}
            pre{background:light-dark(#ede8dd,#35322b);border-radius:6px;padding:.65em;overflow:auto}
            pre code{padding:0;background:none}
            table{border-collapse:collapse;display:block;max-width:100%;overflow-x:auto}
            th,td{padding:.3em .55em;border:1px solid light-dark(#dfddd3,#44413a);text-align:left}
            th{background:light-dark(#ede8dd,#35322b)}
            blockquote{padding-left:.8em;border-left:2px solid light-dark(#b89e8e,#80695a)}
            hr{border:0;border-top:1px solid light-dark(#dfddd3,#44413a)}
            a[data-citation]{color:light-dark(#9f503a,#e8a086);text-decoration:underline;text-underline-offset:2px}
            .note-math:has(math[display=block]){display:block;max-width:100%;overflow-x:auto;padding:.2em 0}
            .note-math math{font-size:1.05em}
            .note-math:has(math:not([display=block])){display:inline-block;max-width:100%;vertical-align:middle;overflow-x:auto}
            """,
        body: "<main></main>")

    private static let script = """
        const content=document.querySelector('main');let lastSize='';
        const report=window.reportAnswerSize=(force=false)=>{
          const {width,height}=content.getBoundingClientRect(),fontSize=parseFloat(getComputedStyle(document.body).fontSize);
          const key=width+'|'+height+'|'+fontSize;if(width<=0||height<=0||(!force&&key===lastSize))return;
          lastSize=key;window.webkit.messageHandlers.answer?.postMessage({width,height,fontSize});
        };
        new ResizeObserver(()=>report()).observe(content);
        content.addEventListener('click',e=>{
          const a=e.target.closest('a[data-citation]');if(!a)return;
          e.preventDefault();window.webkit.messageHandlers.answer.postMessage({citation:a.dataset.citation});
        });
        window.replaceAnswer=(html,plain,reset)=>{
          if(reset){getSelection()?.removeAllRanges();content.replaceChildren();}
          const template=document.createElement('template');
          if(plain){const p=document.createElement('p');p.style.whiteSpace='pre-wrap';p.textContent=plain;template.content.append(p);}
          else template.innerHTML=html;
          const next=Array.from(template.content.childNodes);let i=0;
          while(i<next.length&&content.childNodes[i]?.isEqualNode(next[i]))i++;
          while(content.childNodes.length>i)content.lastChild.remove();
          for(;i<next.length;i++)content.append(next[i]);
          report(reset);
        };
        """
}

private final class SidebarAnswerWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) {
            nextResponder?.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

extension AssistantMarkdownCanvas: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { context.coordinator.makeView() }
    func updateNSView(_ view: WKWebView, context: Context) { context.coordinator.update(self) }
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) { coordinator.stop() }
}
