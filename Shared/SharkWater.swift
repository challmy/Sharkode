import SwiftUI
import WebKit

struct SharkWater: View {
    var active: Bool
    var swimIn = false
    var fishOnly = false
    var nativeGrid = false
    var notice = ""
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.colorScheme) private var scheme
    @State private var painted = false
    var body: some View {
        ZStack {
            Ocean(dark: (nativeGrid || fishOnly) && scheme == .dark, active: active, motion: !reduce, fishOnly: fishOnly, nativeGrid:nativeGrid, notice:notice, painted: { painted = $0 })
                .mask {
                    if swimIn && !reduce {
                        GeometryReader { geo in
                            HStack(spacing:0) {
                                Rectangle().frame(width:geo.size.width)
                                LinearGradient(colors:[.black,.clear],startPoint:.leading,endPoint:.trailing).frame(width:52)
                            }.offset(x: painted ? 0 : -geo.size.width - 52)
                        }
                    } else { Rectangle() }
                }
            if !painted && !fishOnly && !nativeGrid && (!swimIn || reduce) {
                GeometryReader { proxy in
                    Image("OceanStill").resizable().scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height).clipped()
                }
                .transition(.opacity)
            }
        }.animation(reduce ? nil : .easeOut(duration:swimIn ? 0.68 : 0.18), value:painted)
         .allowsHitTesting(false).accessibilityHidden(true)
    }
}

@MainActor private struct Ocean {
    let dark: Bool
    let active: Bool
    let motion: Bool
    let fishOnly: Bool
    let nativeGrid: Bool
    let notice: String
    let painted: (Bool) -> Void
    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let painted: (Bool) -> Void
        init(painted: @escaping (Bool) -> Void) { self.painted = painted }
        private var last: String?
        private var desired = ""
        private var loaded = false
        private static let html = NSDataAsset(name: "Ocean").flatMap { String(data: $0.data, encoding: .utf8) }
        func make(fishOnly: Bool, nativeGrid:Bool=false) -> WKWebView {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            #if os(iOS)
            config.userContentController.addUserScript(WKUserScript(source:"window.sharkodeMobile=true;", injectionTime:.atDocumentStart, forMainFrameOnly:true))
            #endif
            if nativeGrid {
                config.userContentController.addUserScript(WKUserScript(source:"window.sharkodeNativeGrid=true;",injectionTime:.atDocumentStart,forMainFrameOnly:true))
            }
            if fishOnly {
                config.userContentController.addUserScript(WKUserScript(source:"window.sharkodeFishOnly=true;", injectionTime:.atDocumentStart, forMainFrameOnly:true))
            }
            let view = WKWebView(frame: .zero, configuration: config)
            view.navigationDelegate = self
            #if os(iOS)
            if nativeGrid || fishOnly {
                view.isOpaque=false; view.backgroundColor = .clear
                view.scrollView.backgroundColor = .clear; view.underPageBackgroundColor = .clear
            }
            view.scrollView.isScrollEnabled = false
            view.isUserInteractionEnabled = false
            #endif
            load(view)
            return view
        }
        private func load(_ view: WKWebView) {
            loaded = false
            last = nil
            if let html = Self.html { view.loadHTMLString(html, baseURL: nil) }
        }
        func update(_ view: WKWebView, _ active: Bool, _ motion: Bool, _ notice: String, _ dark: Bool) {
            let encoded = (try? JSONEncoder().encode(notice)).flatMap {String(data:$0, encoding:.utf8)} ?? "\"\""
            desired = "window.oceanState(\(active),\(motion),\(encoded),\(dark))"
            apply(view)
        }
        private func apply(_ view: WKWebView) {
            guard loaded, !desired.isEmpty, last != desired else { return }
            last = desired
            view.evaluateJavaScript(desired)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loaded = true
            apply(webView)
            webView.callAsyncJavaScript("""
                if (typeof window.oceanState !== "function") return false;
                while (!window.oceanReady) await new Promise(resolve => requestAnimationFrame(resolve));
                return true;
                """, arguments: [:], in: nil, in: .page) { [weak self] result in
                    if case .success(let value) = result, value as? Bool == true { self?.painted(true) }
                }
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { painted(false); load(webView) }
    }
    func makeCoordinator() -> Coordinator { Coordinator(painted: painted) }
}
#if os(iOS)
extension Ocean: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { context.coordinator.make(fishOnly:fishOnly,nativeGrid:nativeGrid) }
    func updateUIView(_ view: WKWebView, context: Context) { context.coordinator.update(view, active, motion, notice, dark) }
}
#else
extension Ocean: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { context.coordinator.make(fishOnly:fishOnly) }
    func updateNSView(_ view: WKWebView, context: Context) { context.coordinator.update(view, active, motion, notice, dark) }
}
#endif
