import Foundation
import WebKit

/// 原生网络桥：接收页面 fetch 转过来的请求，用 URLSession 发送（无 CORS 限制），
/// 再把 HTTP 状态码与响应体（base64）通过 callAsyncJavaScript 回传给页面。
final class NativeBridge: NSObject, WKScriptMessageHandler {

    weak var webView: WKWebView?
    private var tasks: [String: URLSessionDataTask] = [:]

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 180
        cfg.timeoutIntervalForResource = 900
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        return URLSession(configuration: cfg)
    }()

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let id = body["id"] as? String else { return }

        // 页面主动取消（AbortController）
        if (body["abort"] as? Bool) == true {
            tasks[id]?.cancel()
            tasks[id] = nil
            return
        }

        guard let urlStr = body["url"] as? String, let url = URL(string: urlStr) else { return }

        var req = URLRequest(url: url)
        let method = ((body["method"] as? String) ?? "GET").uppercased()
        req.httpMethod = method
        if let headers = body["headers"] as? [String: String] {
            for (k, v) in headers where !k.isEmpty && k.lowercased() != "content-length" {
                req.setValue(v, forHTTPHeaderField: k)
            }
        }
        if method != "GET" && method != "HEAD",
           let b64 = body["bodyB64"] as? String, !b64.isEmpty,
           let data = Data(base64Encoded: b64) {
            req.httpBody = data
        }

        let task = session.dataTask(with: req) { [weak self] data, resp, err in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.tasks[id] = nil
                // 被取消的请求：页面那边已经 reject 了，不用回传
                if let e = err, (e as NSError).code == NSURLErrorCancelled { return }
                guard let wv = self.webView else { return }

                var payload: [String: Any] = [:]
                if let http = resp as? HTTPURLResponse {
                    payload["status"] = http.statusCode
                    payload["contentType"] = http.value(forHTTPHeaderField: "Content-Type") ?? ""
                } else {
                    payload["status"] = 0
                }
                payload["url"] = urlStr
                if let e = err {
                    payload["error"] = e.localizedDescription
                } else {
                    payload["body"] = (data ?? Data()).base64EncodedString()
                }

                wv.callAsyncJavaScript("window.__nfResolve(id, payload)",
                                       arguments: ["id": id, "payload": payload],
                                       in: nil,
                                       in: .page) { _ in }
            }
        }
        tasks[id] = task
        task.resume()
    }
}
