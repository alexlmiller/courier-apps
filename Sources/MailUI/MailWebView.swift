import MailCore
import SwiftUI
import WebKit
#if os(macOS)
import AppKit
typealias PlatformViewRepresentable = NSViewRepresentable
#else
import UIKit
typealias PlatformViewRepresentable = UIViewRepresentable
#endif

/// Renders one message body, which is hostile input (design.md "Reading"). The work app's `MailWebView` (its
/// UI.swift), behind one representable for both platforms: JavaScript off, a CSP first in every document, a
/// compiled content rule list or plain text, a non-persistent data store of its own, `baseURL` nil, only the view's
/// own navigation, links through `Links`, and courier's scripts in their own content world. The view is as
/// tall as its content, so the conversation scrolls, not the message.
private struct FindReportCountKey: EnvironmentKey {
    static let defaultValue: (@Sendable @MainActor (Int) -> Void)? = nil
}

@MainActor
extension EnvironmentValues {
    /// Find in conversation: the text to highlight in this message's page.
    @Entry var findHighlight: String? = nil
    /// Find in conversation: 0-based active match occurrence inside this message, or nil if another message is active.
    @Entry var findActiveIndex: Int? = nil
    /// Find in conversation: reports how many occurrences of `findHighlight` matched in this message's DOM.
    var findReportCount: (@Sendable @MainActor (Int) -> Void)? {
        get { self[FindReportCountKey.self] }
        set { self[FindReportCountKey.self] = newValue }
    }
}

public struct MailWebView: PlatformViewRepresentable {
    @Environment(\.findHighlight) private var highlight
    @Environment(\.findActiveIndex) private var findActiveIndex
    @Environment(\.findReportCount) private var findReportCount
    let document: String
    let mode: RemoteContent.Mode
    /// What the measured height is remembered under, so a reopened message lays out without a jump.
    let heightKey: String
    @Binding var height: CGFloat
    /// Set once the page has been drawn and measured.
    @Binding var ready: Bool
    /// How much larger the page is drawn for the iPhone's text size setting (`MailDocument.zoomed`).
    var textZoom: CGFloat = 1
    let onWhite: Bool
    private var appointment: EmailAppointment?

    func linkAppointments(_ info: EmailAppointment?) -> Self {
        var copy = self
        copy.appointment = info
        return copy
    }

    /// Compiled rule lists by mode. A view whose list is missing shows its message as text until it compiles.
    static var rules: [RemoteContent.Mode: WKContentRuleList] = [:]
    static let rulesCompiled = Notification.Name("CourierRuleListCompiled")
    /// Measured heights, with the width each was measured at.
    static var heights: [String: (width: CGFloat, height: CGFloat)] = [:]
    static var warm: [WKWebView] = []
    /// A message is shown up to this height; a wider one is scaled down to this factor at most.
    static let maxHeight: CGFloat = 60_000, minZoom: CGFloat = 0.6
    /// A mailto: link was clicked: the app opens a draft (never another mail program, never a send).
    public static var onMailto: ((URL) -> Void)?
    /// Hovered link URL on macOS (nil when pointer leaves a link), for instant bottom-left URL preview.
    public static var onHoverLink: ((String?) -> Void)?

    #if os(macOS)
    @MainActor private final class HoverHandler: NSObject, WKScriptMessageHandler {
        static let shared = HoverHandler()
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            let href = (message.body as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            MailWebView.onHoverLink?(href.isEmpty ? nil : href)
        }
    }
    #endif

    public init(document: String, mode: RemoteContent.Mode, heightKey: String, height: Binding<CGFloat>, ready: Binding<Bool> = .constant(true),
                textZoom: CGFloat = 1, onWhite: Bool = false) {
        self.document = document
        self.mode = mode
        self.heightKey = heightKey
        _height = height
        _ready = ready
        self.textZoom = textZoom
        self.onWhite = onWhite
    }

    /// The height remembered for a message at this width: the one measured, or, measured at another width, that
    /// height scaled by how much narrower or wider this is (text reflows about that much).
    static func height(for key: String, width: CGFloat?) -> CGFloat? {
        guard let known = heights[key] else { return nil }
        guard let width, width > 0, known.width > 0, abs(known.width - width) > 1 else { return known.height }
        return min((known.height * known.width / width).rounded(.up), maxHeight)
    }

    /// Compiles the rule lists once per launch, the block-only list first.
    public static func compileRules() {
        guard let store = WKContentRuleListStore.default() else { return }
        for mode in RemoteContent.Mode.allCases {
            store.compileContentRuleList(forIdentifier: RemoteContent.ruleListId(mode), encodedContentRuleList: RemoteContent.ruleJSON(mode)) { list, _ in
                MainActor.assumeIsolated {
                    rules[mode] = list
                    if list != nil { NotificationCenter.default.post(name: rulesCompiled, object: nil) }
                }
            }
        }
    }

    /// Starts WebKit's processes at launch so the first message renders at once (three views on the Mac, two
    /// on the iPhone, design.md "Reading").
    public static func prewarm() {
        compileRules()
        #if os(macOS)
        let n = 3
        #else
        let n = 2
        #endif
        warm = (0..<n).map { _ in
            let v = WKWebView(frame: CGRect(x: 0, y: 0, width: 10, height: 10), configuration: configuration(.none))
            v.loadHTMLString("<html><body>.</body></html>", baseURL: nil)
            return v
        }
    }

    static func configuration(_ mode: RemoteContent.Mode) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        // Each view its own ephemeral store: cookies, cache and HSTS from one message's remote loads can't tie it
        // to another message or account.
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        if let list = rules[mode] { config.userContentController.add(list) }
        config.userContentController.addUserScript(WKUserScript(source: Coordinator.linkTitles, injectionTime: .atDocumentEnd,
                                                                forMainFrameOnly: true, in: Coordinator.world))
        #if os(macOS)
        config.userContentController.add(HoverHandler.shared, contentWorld: Coordinator.world, name: "courierHover")
        config.userContentController.addUserScript(WKUserScript(source: Coordinator.hoverScript, injectionTime: .atDocumentEnd,
                                                                forMainFrameOnly: true, in: Coordinator.world))
        #else
        config.dataDetectorTypes = []
        #endif
        return config
    }

    /// The page scale that makes the content fit (never above 1, and never below `minZoom` with the text zoom
    /// counted in) and its height at that scale. Sizes are in CSS pixels; `pageWidth` is the width the page was laid
    /// out at, which is the view's at `zoom` once WebKit has applied it.
    static func fit(contentWidth: CGFloat, contentHeight: CGFloat, viewWidth: CGFloat, pageWidth: CGFloat = 0, zoom: CGFloat,
                    textZoom: CGFloat = 1) -> (zoom: CGFloat, height: CGFloat) {
        // Before layout WebKit can report its default 980px width with no content yet.
        // Don't shrink the message or count the height padding until there is a layout.
        guard contentHeight > 0 else { return (zoom, 0) }
        var z = zoom
        let laidOut = pageWidth > 0 ? pageWidth : viewWidth / zoom
        if viewWidth > 0, contentWidth > laidOut + 12 { z = max(min(viewWidth / contentWidth, 1), minZoom / textZoom) }
        return (z, min(ceil(contentHeight * z) + 4, maxHeight))
    }

    public func makeCoordinator() -> Coordinator { Coordinator(self) }

    private func make(_ context: Context) -> WKWebView {
        // The warm views only started WebKit's processes: once a real one exists they are not needed.
        Self.warm.removeAll()
        let view = SizingWebView(frame: .zero, configuration: Self.configuration(mode))
        Self.setAppearance(of: view, onWhite: onWhite)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        // Link previews (Force Touch, long press) would load the link's page outside the message's policy.
        view.allowsLinkPreview = false
        let coordinator = context.coordinator
        coordinator.ruleAttached = Self.rules[mode] != nil
        view.onWidthChange = { [weak view, weak coordinator] in
            guard let view, let coordinator, coordinator.loaded != nil else { return }
            coordinator.widthChanged(view)
        }
        #if os(macOS)
        view.setValue(false, forKey: "drawsBackground")
        #else
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        view.scrollView.bounces = false
        #endif
        context.coordinator.mode = mode
        return view
    }

    /// A sender's dark media queries follow the native view, even on a light-only HTML page.
    /// Restore inheritance when Show Original is switched off on the same view.
    static func setAppearance(of view: WKWebView, onWhite: Bool) {
        #if os(iOS)
        view.overrideUserInterfaceStyle = onWhite ? .light : .unspecified
        #else
        view.appearance = onWhite ? NSAppearance(named: .aqua) : nil
        #endif
    }

    private func update(_ view: WKWebView, _ context: Context) {
        if context.coordinator.parent.onWhite != onWhite {
            Self.setAppearance(of: view, onWhite: onWhite)
        }
        let previous = context.coordinator.parent.appointment
        context.coordinator.parent = self
        context.coordinator.select(highlight, activeIndex: findActiveIndex, in: view)
        // A new text size or theme lays the page out again.
        let currentTheme = Theme.current
        guard context.coordinator.loaded != document || context.coordinator.textZoom != textZoom
            || context.coordinator.loadedTheme != currentTheme
            || previous?.id != appointment?.id || previous?.sent != appointment?.sent else { return }
        context.coordinator.load(document, into: view)
    }

    #if os(macOS)
    public func makeNSView(context: Context) -> WKWebView { make(context) }
    public func updateNSView(_ view: WKWebView, context: Context) { update(view, context) }
    #else
    public func makeUIView(context: Context) -> WKWebView { make(context) }
    public func updateUIView(_ view: WKWebView, context: Context) { update(view, context) }
    #endif

    /// Reports width changes, so the height is measured again. On the Mac, vertical scrolling goes to the
    /// conversation: the view is as tall as its message and has nothing to scroll that way.
    final class SizingWebView: WKWebView {
        var onWidthChange: (() -> Void)?
        private var lastWidth: CGFloat = 0

        #if os(macOS)
        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            if abs(size.width - lastWidth) > 0.5 { lastWidth = size.width; onWidthChange?() }
        }

        override func scrollWheel(with event: NSEvent) {
            if abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX), let next = nextResponder { next.scrollWheel(with: event) } else { super.scrollWheel(with: event) }
        }
        #else
        override func layoutSubviews() {
            super.layoutSubviews()
            if abs(bounds.width - lastWidth) > 0.5 { lastWidth = bounds.width; onWidthChange?() }
        }
        #endif
    }

    @MainActor public final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: MailWebView
        var loaded: String?
        var loadedTheme: MailTheme = Theme.current
        var mode = RemoteContent.Mode.none
        private var zoom: CGFloat = 1, natural: CGFloat = 0
        /// The text zoom the loaded page was laid out with.
        private(set) var textZoom: CGFloat = 1
        private var remeasure: DispatchWorkItem?
        /// True from our own `loadHTMLString` until WebKit asks about it: the only navigation ever allowed.
        private var ownLoad = false
        private var appointments: AppointmentLinks?
        private var waiting: NSObjectProtocol?
        /// The view's configuration has this mode's rule list. It may have compiled after the view was made.
        var ruleAttached = false

        init(_ p: MailWebView) { parent = p }

        /// The find text and active match index highlighted in the page, and whether the page has finished loading.
        private var selected: String?
        private var selectedIndex: Int?
        private var finished = false

        /// Highlights every occurrence of `text` in the page and focuses `activeIndex` (0-based) if set; empty clears marks.
        func select(_ text: String?, activeIndex: Int?, in view: WKWebView) {
            let trimmed = text?.trimmingCharacters(in: .whitespaces) ?? ""
            guard trimmed != (selected ?? "") || activeIndex != selectedIndex, finished else { return }
            selected = trimmed.isEmpty ? nil : trimmed
            selectedIndex = activeIndex
            let report = parent.findReportCount
            let args: [String: Any] = [
                "query": trimmed,
                "active": activeIndex ?? -1,
            ]
            view.callAsyncJavaScript(Coordinator.findScript, arguments: args, in: nil, in: Coordinator.world) { result in
                if case let .success(val) = result, let count = val as? NSNumber {
                    report?(count.intValue)
                } else if trimmed.isEmpty {
                    report?(0)
                }
            }
        }

        isolated deinit {
            if let waiting { NotificationCenter.default.removeObserver(waiting) }
        }

        /// No new windows, for any reason.
        public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                            for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

        func load(_ document: String, into view: WKWebView) {
            loaded = document
            loadedTheme = Theme.current
            finished = false
            textZoom = parent.textZoom
            zoom = 1; natural = 0
            setZoom(view, 1)
            // Never HTML without the rule list on this view: the CSP does not cover everything. Until then, text.
            guard let list = MailWebView.rules[mode] else {
                waitForRules(view)
                open(MailDocument.text(PlainText.fromHTML(document)), in: view)
                return
            }
            if !ruleAttached {
                view.configuration.userContentController.add(list)
                ruleAttached = true
            }
            open(document, in: view)
        }

        private func waitForRules(_ view: WKWebView) {
            guard waiting == nil else { return }
            waiting = NotificationCenter.default.addObserver(forName: MailWebView.rulesCompiled, object: nil, queue: .main) { [weak self, weak view] _ in
                MainActor.assumeIsolated {
                    guard let self, let view, MailWebView.rules[self.mode] != nil else { return }
                    if let w = self.waiting { NotificationCenter.default.removeObserver(w); self.waiting = nil }
                    if let d = self.loaded { self.load(d, into: view) }
                }
            }
        }

        private func open(_ document: String, in view: WKWebView) {
            appointments = nil
            view.stopLoading()
            ownLoad = true
            var html = MailDocument.zoomed(document, by: textZoom)
            if !parent.onWhite, Theme.current == .vellum {
                let css = "<style>:root{color:#302c27}a{color:#984324}@media(prefers-color-scheme:dark){:root{color:#f3eee4}a{color:#f4a674}}</style>"
                if let range = html.range(of: "</head>", options: .caseInsensitive) {
                    html.insert(contentsOf: css, at: range.lowerBound)
                } else {
                    html = css + html
                }
            }
            view.loadHTMLString(html, baseURL: nil)
        }

        private func setZoom(_ view: WKWebView, _ z: CGFloat) {
            #if os(macOS)
            if view.pageZoom != z { view.pageZoom = z }
            #else
            if view.pageZoom != z { view.pageZoom = z }
            #endif
        }

        public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            if action.navigationType == .linkActivated {
                if let url = action.request.url {
                    if action.sourceFrame.isMainFrame, let found = appointments?.target(url) {
                        decisionHandler(.cancel)
                        parent.appointment?.open(found)
                        return
                    }
                    switch Links.action(url) {
                    case .browser(let u): Self.openInBrowser(u)
                    case .compose(let u): MailWebView.onMailto?(u)
                    case .refuse: break
                    }
                }
                decisionHandler(.cancel)
                return
            }
            // Anything else the message tries is cancelled: <meta refresh>, forms, frames, redirects.
            let own = ownLoad && action.navigationType == .other && action.targetFrame?.isMainFrame == true
                && action.request.url?.absoluteString == "about:blank"
            if own { ownLoad = false }
            decisionHandler(own ? .allow : .cancel)
        }

        static func openInBrowser(_ url: URL) {
            MeetingLink.open(url)
        }

        public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.measure(webView) }
        }

        public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            webView.evaluateJavaScript(Coordinator.linkTitles, in: nil, in: Coordinator.world, completionHandler: nil)
            if let info = parent.appointment {
                appointments = AppointmentLinks()
                appointments?.decorate(webView, sent: info.sent)
            }
            finished = true
            selected = nil
            selectedIndex = nil
            select(parent.highlight, activeIndex: parent.findActiveIndex, in: webView)
            for delay in [0.0, 0.35] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.measure(webView) } }
        }

        func widthChanged(_ view: WKWebView) {
            if natural > 0 {
                let z = max(min(view.bounds.width / natural, 1), MailWebView.minZoom / textZoom)
                if abs(z - zoom) > 0.005 { zoom = z; setZoom(view, z) }
            }
            remeasure?.cancel()
            let work = DispatchWorkItem { [weak self, weak view] in
                MainActor.assumeIsolated { if let self, let view { self.measure(view) } }
            }
            remeasure = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
        }

        func measure(_ webView: WKWebView) {
            webView.evaluateJavaScript(Coordinator.measureJS, in: nil, in: Coordinator.world) { result in
                guard case let .success(v) = result, let a = v as? [NSNumber], a.count == 3, a[0].doubleValue >= 0 else { return }  // an empty message measures 0 and is still ready
                // Overflow is judged by the width the page was laid out at: measured before WebKit applies a new zoom,
                // the view's width at that zoom would make it look too wide.
                let fit = MailWebView.fit(contentWidth: CGFloat(a[1].doubleValue), contentHeight: CGFloat(a[0].doubleValue),
                                          viewWidth: webView.bounds.width, pageWidth: CGFloat(a[2].doubleValue),
                                          zoom: self.zoom, textZoom: self.textZoom)
                if abs(fit.zoom - self.zoom) > 0.005 {
                    self.zoom = fit.zoom; self.natural = CGFloat(a[1].doubleValue)
                    self.setZoom(webView, fit.zoom)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.measure(webView) }
                    return
                }
                // Measured at commit, before the page has laid out, a body reads 0: dropping the placeholder then would
                // blank it until the next measure. An empty message is still ready once the load finishes.
                if fit.height < 1, !self.finished { return }
                if abs(self.parent.height - fit.height) > 0.5 { self.parent.height = fit.height }
                if !self.parent.ready { self.parent.ready = true }
                // Remembered for messages opened this launch, within a bound.
                if MailWebView.heights.count >= 2_000 { MailWebView.heights.removeAll(keepingCapacity: true) }
                MailWebView.heights[self.parent.heightKey] = (webView.bounds.width, fit.height)
            }
        }

        // The work app's two scripts. They run in their own world (page content cannot reach its globals or
        // prototypes) and never read a property of `document` itself, which a message can clobber.
        static let world = WKContentWorld.defaultClient

        /// Every title the message has is taken out, then each link gets its own, made from where it goes.
        static let linkTitles = "(function(){var D=Document.prototype,E=Element.prototype,N=Node.prototype,S='http://www.w3.org/2000/svg',X='http://www.w3.org/1999/xlink';" +
            "function all(s){return D.querySelectorAll.call(document,s)}" +
            "function say(p,h,href){return (p==='http:'||p==='https:')?'Opens '+h+'\\n'+href:(p==='mailto:'?'Write to '+href.slice(7).split('?')[0]:'Blocked link ('+p+')')}" +
            "var t=all('[*|title]');for(var i=0;i<t.length;i++){var n=E.getAttributeNames.call(t[i]);for(var j=0;j<n.length;j++){if(/(^|:)title$/i.test(n[j]))E.removeAttribute.call(t[i],n[j])}}" +
            "var s=all('title');for(var i=0;i<s.length;i++){if(Object.getOwnPropertyDescriptor(E,'namespaceURI').get.call(s[i])===S)E.remove.call(s[i])}" +
            "var l=all('a[href],area[href]');for(var i=0;i<l.length;i++){var a=l[i];if(a instanceof HTMLAnchorElement||a instanceof HTMLAreaElement)a.title=say(a.protocol,a.hostname,a.href)}" +
            "var g=all('a');for(var i=0;i<g.length;i++){var a=g[i];if(!(a instanceof SVGAElement))continue;" +
            "var h=a.href.baseVal||E.getAttributeNS.call(a,X,'href')||'';if(!h)continue;var u=null;try{u=new URL(h)}catch(e){}" +
            "var tt=D.createElementNS.call(document,S,'title');tt.textContent=u?say(u.protocol,u.hostname,u.href):'Blocked link';" +
            "N.insertBefore.call(a,tt,Object.getOwnPropertyDescriptor(N,'firstChild').get.call(a))}})()"

        /// Isolated-world hover listener reporting hovered `a[href]` targets to macOS for instant URL preview.
        static let hoverScript = """
            (function(){
              if(window.__courierHover)return;
              window.__courierHover=true;
              var last='';
              function send(u){if(u===last)return;last=u;try{window.webkit.messageHandlers.courierHover.postMessage(u)}catch(e){}}
              function linkFor(t){while(t&&t.nodeType===1){if(t.tagName==='A'&&t.href)return t.href;t=t.parentElement}return '';}
              document.addEventListener('mouseover',function(e){send(linkFor(e.target))},true);
              document.addEventListener('mouseout',function(e){if(!e.relatedTarget||!linkFor(e.relatedTarget))send('')},true);
              window.addEventListener('blur',function(){send('')});
            })()
            """

        /// Isolated-world DOM highlighter: wraps all case-insensitive occurrences of `query` in `<mark data-courier-find>`,
        /// styles the `active` occurrence distinctly, scrolls it into view, and returns the total match count.
        static let findScript = """
            var marks=document.querySelectorAll('mark[data-courier-find]');
            for(var i=0;i<marks.length;i++){
              var m=marks[i],p=m.parentNode;
              if(!p)continue;
              while(m.firstChild)p.insertBefore(m.firstChild,m);
              p.removeChild(m);
              p.normalize();
            }
            if(!query||!document.body)return 0;
            var q=query.toLowerCase(),ql=q.length;
            var walker=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT,null);
            var nodes=[],n;
            while((n=walker.nextNode())){
              var tag=n.parentElement?n.parentElement.tagName:'';
              if(tag==='SCRIPT'||tag==='STYLE'||tag==='NOSCRIPT')continue;
              if(n.nodeValue&&n.nodeValue.toLowerCase().indexOf(q)!==-1)nodes.push(n);
            }
            var all=[];
            for(var k=0;k<nodes.length;k++){
              var node=nodes[k],val=node.nodeValue,low=val.toLowerCase(),idx=0,pos;
              var frag=document.createDocumentFragment();
              while((pos=low.indexOf(q,idx))!==-1){
                if(pos>idx)frag.appendChild(document.createTextNode(val.slice(idx,pos)));
                var mk=document.createElement('mark');
                mk.setAttribute('data-courier-find','1');
                mk.style.background='rgba(217,119,6,0.28)';
                mk.style.color='inherit';
                mk.style.borderRadius='2px';
                mk.style.padding='0 1px';
                mk.textContent=val.slice(pos,pos+ql);
                frag.appendChild(mk);
                all.push(mk);
                idx=pos+ql;
              }
              if(idx<val.length)frag.appendChild(document.createTextNode(val.slice(idx)));
              if(node.parentNode)node.parentNode.replaceChild(frag,node);
            }
            if(active>=0&&active<all.length){
              var cur=all[active];
              cur.style.background='rgba(217,119,6,0.72)';
              cur.style.outline='1px solid rgba(180,83,9,0.85)';
              cur.scrollIntoView({block:'center',behavior:'smooth'});
            }
            return all.length;
            """

        /// The content's bottom and right edge, the widest the page wants to be, and the viewport's width, all in the
        /// viewport's pixels. The root's own width is in its zoomed pixels (`MailDocument.zoomed`), so it is scaled back:
        /// otherwise a page zoomed below 1 for a small text size would look wider than the view and be shrunk again.
        static let measureJS = "(function(){var D=Document.prototype,E=Element.prototype;function g(o,p,x){return Object.getOwnPropertyDescriptor(o,p).get.call(x)}" +
            "var b=g(D,'body',document);if(!b)return null;var r=D.createRange.call(document);r.selectNodeContents(b);var q=r.getBoundingClientRect(),e=g(D,'documentElement',document);" +
            "return [Math.ceil(q.bottom),Math.ceil(Math.max(q.right,g(E,'scrollWidth',b),e?g(E,'scrollWidth',e)*(parseFloat(getComputedStyle(e).zoom)||1):0)),window.innerWidth]})()"
    }
}
