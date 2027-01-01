import Foundation
import WebKit
import UIKit
import Photos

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

        // 保存成品到相册（图片 / 视频）
        if message.name == "nativeSave" {
            handleNativeSave(id: id, body: body)
            return
        }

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

    // MARK: - 保存成品到系统相册

    private func handleNativeSave(id: String, body: [String: Any]) {
        guard let urlStr = body["url"] as? String, !urlStr.isEmpty, let url = URL(string: urlStr) else {
            resolveSave(id: id, ok: false, error: "链接无效")
            return
        }
        let kind = (body["kind"] as? String) ?? "image"
        let isLocal = url.isFileURL

        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            guard status == .authorized || status == .limited else {
                self?.resolveSave(id: id, ok: false, error: "没有相册写入权限，请在系统设置里允许")
                return
            }
            if isLocal {
                self?.writeToLibrary(url: url, kind: kind, id: id)
                return
            }
            let task = self?.session.downloadTask(with: url) { localURL, resp, err in
                guard let self = self else { return }
                if let e = err {
                    self.resolveSave(id: id, ok: false, error: "下载失败：\(e.localizedDescription)")
                    return
                }
                guard let localURL = localURL else {
                    self.resolveSave(id: id, ok: false, error: "下载失败：没有拿到文件")
                    return
                }
                if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    self.resolveSave(id: id, ok: false, error: "下载失败：HTTP \(http.statusCode)")
                    return
                }
                let ext: String
                if kind == "video" {
                    let mime = (resp?.mimeType ?? "").lowercased()
                    ext = mime.contains("quicktime") ? "mov" : "mp4"
                } else {
                    ext = "jpg"
                }
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("liblib_save_\(UUID().uuidString).\(ext)")
                do {
                    try? FileManager.default.removeItem(at: tmp)
                    try FileManager.default.moveItem(at: localURL, to: tmp)
                } catch {
                    self.resolveSave(id: id, ok: false, error: "文件写入失败")
                    return
                }
                self.writeToLibrary(url: tmp, kind: kind, id: id)
            }
            task?.resume()
        }
    }

    private func writeToLibrary(url: URL, kind: String, id: String) {
        PHPhotoLibrary.shared().performChanges({
            if kind == "video" {
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .video, fileURL: url, options: nil)
            } else if let img = UIImage(contentsOfFile: url.path) {
                PHAssetChangeRequest.creationRequestForAsset(from: img)
            }
        }, completionHandler: { [weak self] success, error in
            if kind == "video" {
                try? FileManager.default.removeItem(at: url)
            }
            if success {
                self?.resolveSave(id: id, ok: true, error: nil)
            } else {
                let msg = error?.localizedDescription ?? "创建相册资源失败"
                self?.resolveSave(id: id, ok: false, error: msg)
            }
        })
    }

    private func resolveSave(id: String, ok: Bool, error: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let wv = self?.webView else { return }
            var payload: [String: Any] = ["ok": ok]
            if let e = error { payload["error"] = e }
            wv.callAsyncJavaScript("window.__nsResolve(id, payload)",
                                   arguments: ["id": id, "payload": payload],
                                   in: nil,
                                   in: .page) { _ in }
        }
    }
}
