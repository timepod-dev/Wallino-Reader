import CoreData
import Factory
import SafariServices
import SwiftUI
import WallabagKit
import WebKit

#if os(iOS)
    /// Scroll progress math for the reader. Progress is a fraction of the
    /// scrollable height, measured from the top of the content including the
    /// content insets so it survives layout and inset changes.
    private enum ReadProgress {
        static func scrollableHeight(of scrollView: UIScrollView) -> CGFloat {
            scrollView.contentSize.height
                + scrollView.adjustedContentInset.top
                + scrollView.adjustedContentInset.bottom
                - scrollView.bounds.height
        }

        static func fraction(of scrollView: UIScrollView) -> Double {
            let height = scrollableHeight(of: scrollView)
            guard height > 0 else { return 0 }
            let offset = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
            return Double(min(1, max(0, offset / height)))
        }

        static func isAtTop(_ scrollView: UIScrollView) -> Bool {
            let topOffset = -scrollView.adjustedContentInset.top
            return scrollView.contentOffset.y <= max(topOffset + 8, 8)
        }

        static func contentOffset(for progress: Float, in scrollView: UIScrollView) -> CGFloat? {
            let height = scrollableHeight(of: scrollView)
            guard height > 0 else { return nil }
            return -scrollView.adjustedContentInset.top + CGFloat(progress) * height
        }
    }

    struct WebView: UIViewRepresentable {
        var entry: Entry
        @EnvironmentObject var appSetting: AppSetting
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.scenePhase) private var scenePhase
        @Binding var progress: Double
        var annotationEditor: AnnotationEditorViewModel
        /// Space reserved at the top for the overlay (progress bar and tags) that
        /// sits above the article without taking part in the layout.
        var topInset: CGFloat = 0

        func makeCoordinator() -> Coordinator {
            Coordinator(self, appSetting: appSetting)
        }

        class Coordinator: NSObject, WKNavigationDelegate, UIScrollViewDelegate, WKScriptMessageHandler {
            @CoreDataViewContext var context: NSManagedObjectContext
            var appSetting: AppSetting

            private var webView: WebView
            weak var wkWebView: WKWebView?
            /// Last content rendered, used to reload the web view when an entry
            /// is refreshed/repaired without recreating the whole view.
            var lastLoadedContent: String?
            /// Light theme stylesheet of the last render, so switching the theme
            /// reloads an already open article.
            var lastLoadedThemeStyleSheet: String?
            private var lastScenePhase: ScenePhase?

            init(_ webView: WebView, appSetting: AppSetting) {
                self.webView = webView
                self.appSetting = appSetting
                super.init()
            }

            func attach(_ webView: WKWebView) {
                wkWebView = webView
                self.webView.annotationEditor.webView = webView
            }

            func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
                guard message.name == "annotation",
                      let body = message.body as? [String: Any],
                      let type = body["type"] as? String
                else {
                    return
                }

                switch type {
                case "showAdd":
                    let quote = body["quote"] as? String ?? ""
                    let ranges = parseRanges(body["ranges"])
                    webView.annotationEditor.presentAdd(quote: quote, ranges: ranges, entryId: webView.entry.id)
                case "showEdit":
                    let id = intValue(body["id"])
                    let text = body["text"] as? String ?? ""
                    let quote = body["quote"] as? String ?? ""
                    webView.annotationEditor.presentEdit(id: id, quote: quote, text: text)
                default:
                    break
                }
            }

            func displayAnnotations(in webView: WKWebView) {
                var annotations: [[String: Any]] = []

                for annotation in self.webView.entry.annotations {
                    let ranges = annotation.rangesArray
                    guard !ranges.isEmpty else {
                        continue
                    }

                    let rangesJSON = ranges.map { range -> [String: Any] in
                        [
                            "start": range.start,
                            "startOffset": range.startOffset,
                            "end": range.end,
                            "endOffset": range.endOffset,
                        ]
                    }

                    annotations.append([
                        "id": annotation.id,
                        "text": annotation.text ?? "",
                        "ranges": rangesJSON,
                    ])
                }

                guard !annotations.isEmpty,
                      let data = try? JSONSerialization.data(withJSONObject: annotations),
                      let json = String(data: data, encoding: .utf8)
                else {
                    return
                }

                webView.evaluateJavaScript("window.__wallinoDisplayAnnotations(\(json))")
            }

            private func parseRanges(_ value: Any?) -> [AnnotationRange] {
                guard let rawRanges = value as? [[String: Any]] else {
                    return []
                }

                return rawRanges.compactMap { raw in
                    guard let start = raw["start"] as? String,
                          let end = raw["end"] as? String
                    else {
                        return nil
                    }

                    return AnnotationRange(
                        start: start,
                        startOffset: intValue(raw["startOffset"]),
                        end: end,
                        endOffset: intValue(raw["endOffset"])
                    )
                }
            }

            private func intValue(_ value: Any?) -> Int {
                if let number = value as? NSNumber {
                    return number.intValue
                }
                if let string = value as? String, let parsed = Int(string) {
                    return parsed
                }
                return 0
            }

            /// Saves the position when the scene leaves the foreground and
            /// restores it when it becomes active again.
            ///
            /// WebKit resets the scroll view offset when the app resumes without
            /// reloading the page or calling `didFinish`, so the `didFinish`
            /// restore never runs. Restoring is limited to the top of the article
            /// and a saved progress above zero, so an already positioned reader
            /// is never scrolled up by a stale offset.
            func handleScenePhase(_ scenePhase: ScenePhase, in webView: WKWebView) {
                guard let previous = lastScenePhase else {
                    lastScenePhase = scenePhase
                    return
                }
                guard previous != scenePhase else { return }
                lastScenePhase = scenePhase

                switch scenePhase {
                case .active:
                    restoreAfterForeground(in: webView)
                case .inactive, .background:
                    if previous == .active || previous == .inactive {
                        saveProgress(webView.scrollView)
                    }
                @unknown default:
                    break
                }
            }

            private func restoreAfterForeground(in webView: WKWebView) {
                // WebKit may reset the offset slightly after the scene becomes
                // active, so check a few times instead of only once.
                for delay in [0.0, 0.35, 1.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak webView] in
                        guard let self, let webView else { return }
                        self.restoreProgressIfAtTop(in: webView)
                    }
                }
            }

            private func restoreProgressIfAtTop(in webView: WKWebView) {
                guard self.webView.entry.readProgress > 0,
                      ReadProgress.isAtTop(webView.scrollView) else { return }

                webViewToLastPosition(in: webView)
            }

            func webViewToLastPosition(in webView: WKWebView, attempt: Int = 0) {
                let progress = self.webView.entry.readProgress
                guard progress > 0 else { return }

                let scrollView = webView.scrollView
                if let target = ReadProgress.contentOffset(for: progress, in: scrollView) {
                    scrollView.setContentOffset(
                        CGPoint(x: 0.0, y: target),
                        animated: false
                    )
                    return
                }

                // Content not ready yet, try again after a minimal delay
                guard attempt < 40 else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    self.webViewToLastPosition(in: webView, attempt: attempt + 1)
                }
            }

            func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
                webView.fontSizePercent(appSetting.webFontSizePercent)
                displayAnnotations(in: webView)
                self.webViewToLastPosition(in: webView)
            }

            func webView(_: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
                guard let urlTarget = navigationAction.request.url else {
                    decisionHandler(.cancel)
                    return
                }

                let urlAbsolute = urlTarget.absoluteString

                if urlAbsolute.hasPrefix(Bundle.main.bundleURL.absoluteString) || urlAbsolute == "about:blank" {
                    decisionHandler(.allow)
                    return
                }

                if navigationAction.targetFrame?.isMainFrame == false {
                    decisionHandler(.allow)
                    return
                }

                let safariController = SFSafariViewController(url: urlTarget)
                safariController.modalPresentationStyle = .overFullScreen

                UIApplication.shared.open(urlTarget, options: [:], completionHandler: nil)
                decisionHandler(.cancel)
            }

            func scrollViewDidScroll(_ scrollView: UIScrollView) {
                webView.progress = ReadProgress.fraction(of: scrollView)
            }

            func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
                if !decelerate {
                    saveProgress(scrollView)
                }
            }

            func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
                saveProgress(scrollView)
            }

            private func saveProgress(_ scrollView: UIScrollView) {
                guard ReadProgress.scrollableHeight(of: scrollView) > 0 else { return }
                let fraction = ReadProgress.fraction(of: scrollView)
                context.perform {
                    self.webView.entry.readProgress = Float(fraction)
                    try? self.context.save()
                }
            }
        }

        func makeUIView(context: Context) -> WKWebView {
            AnnotationEditMenu.install()

            let userContentController = WKUserContentController()
            userContentController.add(context.coordinator, name: "annotation")

            let configuration = WKWebViewConfiguration()
            configuration.userContentController = userContentController

            let webView = WKWebView(frame: .zero, configuration: configuration)
            webView.navigationDelegate = context.coordinator
            webView.scrollView.delegate = context.coordinator
            webView.isOpaque = false
            webView.backgroundColor = .clear
            webView.scrollView.backgroundColor = .clear
            webView.scrollView.contentInsetAdjustmentBehavior = .always
            applyTopInset(to: webView)

            context.coordinator.attach(webView)

            loadContent(into: webView, context: context)

            return webView
        }

        func updateUIView(_ webView: WKWebView, context: Context) {
            context.coordinator.handleScenePhase(scenePhase, in: webView)
            webView.fontSizePercent(appSetting.webFontSizePercent)
            applyTopInset(to: webView)
            loadContent(into: webView, context: context)
        }

        /// Keeps the article clear of the overlay (progress bar and tags) while
        /// still letting it scroll underneath once the reader moves down.
        private func applyTopInset(to webView: WKWebView) {
            webView.scrollView.contentInset.top = topInset
            webView.scrollView.verticalScrollIndicatorInsets.top = topInset
        }

        /// Loads the entry into the web view and reloads it when the content or
        /// the active light theme changes.
        private func loadContent(into webView: WKWebView, context: Context) {
            let content = entry.titleHtml + (entry.content ?? "")
            let themeStyleSheet = appSetting.activeLightTheme(for: colorScheme)?.articleStyleSheet
            let contentChanged = content != context.coordinator.lastLoadedContent
            let themeChanged = themeStyleSheet != context.coordinator.lastLoadedThemeStyleSheet

            guard contentChanged || themeChanged else {
                return
            }

            context.coordinator.lastLoadedContent = content
            context.coordinator.lastLoadedThemeStyleSheet = themeStyleSheet
            webView.load(
                content: content,
                justify: UserDefaults.standard.bool(forKey: "justifyArticle"),
                themeStyleSheet: themeStyleSheet
            )
        }
    }
#endif

#if os(macOS)
    struct WebView: NSViewRepresentable {
        var entry: Entry
        @EnvironmentObject var appSetting: AppSetting
        @Environment(\.colorScheme) private var colorScheme
        @Binding var progress: Double

        func makeNSView(context: Context) -> WKWebView {
            let webView = WKWebView(frame: .zero)
            webView.navigationDelegate = context.coordinator
            webView.scrollView.delegate = context.coordinator
            loadContent(into: webView, context: context)

            return webView
        }

        func updateNSView(_ nsView: WKWebView, context: Context) {
            nsView.fontSizePercent(appSetting.webFontSizePercent)
            loadContent(into: nsView, context: context)
        }

        /// Loads the entry into the web view and reloads it when the content or
        /// the active light theme changes.
        private func loadContent(into webView: WKWebView, context: Context) {
            let content = entry.titleHtml + (entry.content ?? "")
            let themeStyleSheet = appSetting.activeLightTheme(for: colorScheme)?.articleStyleSheet
            let contentChanged = content != context.coordinator.lastLoadedContent
            let themeChanged = themeStyleSheet != context.coordinator.lastLoadedThemeStyleSheet

            guard contentChanged || themeChanged else {
                return
            }

            context.coordinator.lastLoadedContent = content
            context.coordinator.lastLoadedThemeStyleSheet = themeStyleSheet
            webView.load(content: content, justify: false, themeStyleSheet: themeStyleSheet)
        }

        func makeCoordinator() -> Coordinator {
            Coordinator(self, appSetting: appSetting)
        }

        class Coordinator: NSObject, WKNavigationDelegate, NSScrollViewDelegate {
            @CoreDataViewContext var context: NSManagedObjectContext
            var appSetting: AppSetting

            private var webView: WebView

            /// Last content rendered, used to reload the web view when an entry
            /// is refreshed/repaired without recreating the whole view.
            var lastLoadedContent: String?
            /// Light theme stylesheet of the last render, so switching the theme
            /// reloads an already open article.
            var lastLoadedThemeStyleSheet: String?

            init(_ webView: WebView, appSetting: AppSetting) {
                self.webView = webView
                self.appSetting = appSetting
                super.init()
            }

            func webViewToLastPosition(in webView: WKWebView, attempt: Int = 0) {
                let progress = self.webView.entry.readProgress
                guard progress > 0 else { return }

                let scrollableHeight = webView.scrollView.contentSize.height - webView.bounds.height
                if scrollableHeight > 0 {
                    let target = CGFloat(progress) * scrollableHeight
                    webView.scrollView.setContentOffset(CGPoint(x: 0.0, y: target))
                    return
                }

                // Content not ready yet, try again after a minimal delay
                guard attempt < 40 else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    self.webViewToLastPosition(in: webView, attempt: attempt + 1)
                }
            }

            func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
                webViewToLastPosition(in: webView)
                webView.fontSizePercent(appSetting.webFontSizePercent)
            }

            func webView(_: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
                guard let urlTarget = navigationAction.request.url else {
                    decisionHandler(.cancel)
                    return
                }

                let urlAbsolute = urlTarget.absoluteString

                if urlAbsolute.hasPrefix(Bundle.main.bundleURL.absoluteString) || urlAbsolute == "about:blank" {
                    decisionHandler(.allow)
                    return
                }

                if navigationAction.targetFrame?.isMainFrame == false {
                    decisionHandler(.allow)
                    return
                }

                decisionHandler(.cancel)
            }

            func scrollViewDidScroll(_ scrollView: NSScrollView) {
                let scrollableHeight = scrollView.contentSize.height - scrollView.bounds.height
                if scrollableHeight > 0 {
                    webView.progress = scrollView.contentOffset.y / scrollableHeight
                } else {
                    webView.progress = 0
                }
            }

            func scrollViewDidEndDragging(_ scrollView: NSScrollView, willDecelerate decelerate: Bool) {
                if !decelerate {
                    saveProgress(scrollView)
                }
            }

            func scrollViewDidEndScrolling(_ scrollView: NSScrollView) {
                saveProgress(scrollView)
            }

            private func saveProgress(_ scrollView: NSScrollView) {
                let scrollableHeight = scrollView.contentSize.height - scrollView.bounds.height
                guard scrollableHeight > 0 else { return }
                let fraction = scrollView.contentOffset.y / scrollableHeight
                context.perform {
                    self.webView.entry.readProgress = Float(fraction)
                    try? self.context.save()
                }
            }
        }
    }

#endif

// struct WebView_Previews: PreviewProvider {
//    static var entry: Entry = {
//        let entry = Entry()
//        entry.title = "Test"
//        entry.content = "<p>Nice Content</p>"
//        return entry
//    }()
//
//    static var previews: some View {
//        Group {
//            WebView(
//                entry: entry, progress: .constant(0.5)
//            ).environmentObject(AppSetting())
//            .colorScheme(.light)
//            WebView(
//                entry: entry, progress: .constant(0.5)
//            ).environmentObject(AppSetting())
//            .colorScheme(.dark)
//        }
//    }
// }
