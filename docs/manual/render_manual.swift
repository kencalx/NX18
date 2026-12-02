// Renders docs/manual/manual.html to a paginated PDF: one PDF page per .pg section (420 x 595 pt, A5).
//   swift docs/manual/render_manual.swift docs/manual/manual.html docs/manual/NX18-Manual.pdf
import AppKit
import PDFKit
import WebKit

let a = CommandLine.arguments
guard a.count == 3 else { print("usage: render_manual.swift manual.html out.pdf"); exit(2) }
let input = URL(fileURLWithPath: a[1]), output = URL(fileURLWithPath: a[2])
let pageW = 420.0, pageH = 595.0

final class Book: NSObject, WKNavigationDelegate {
    let view = WKWebView(frame: NSRect(x: 0, y: 0, width: pageW, height: pageH * 20))
    override init() { super.init(); view.navigationDelegate = self }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            webView.evaluateJavaScript("document.querySelectorAll('.pg').length") { n, _ in
                let pages = (n as? Int) ?? 0
                guard pages > 0 else { print("no .pg sections"); exit(1) }
                webView.setFrameSize(NSSize(width: pageW, height: pageH * Double(pages)))
                let doc = PDFDocument()
                func one(_ i: Int) {
                    if i == pages { doc.write(to: output); print("wrote \(output.lastPathComponent): \(pages) pages"); exit(0) }
                    let c = WKPDFConfiguration(); c.rect = CGRect(x: 0, y: pageH * Double(i), width: pageW, height: pageH)
                    webView.createPDF(configuration: c) { r in
                        guard case .success(let data) = r, let p = PDFDocument(data: data)?.page(at: 0) else { print("page \(i + 1) failed"); exit(1) }
                        doc.insert(p, at: doc.pageCount); one(i + 1)
                    }
                }
                one(0)
            }
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let book = Book()
book.view.loadFileURL(input, allowingReadAccessTo: input.deletingLastPathComponent().deletingLastPathComponent())
DispatchQueue.main.asyncAfter(deadline: .now() + 30) { print("timed out"); exit(1) }
app.run()
