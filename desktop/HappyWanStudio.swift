import Cocoa
import WebKit
import Foundation
import CryptoKit
import Darwin

let TOKEN_PLAN_BASE = "https://token-plan.maas.qianwenaiapi.com"
let MAAS_BASE = "https://maas.qianwenaiapi.com"
let QIANWEN_AUTH_BASE = "https://t.qianwenai.com"
let QIANWEN_API_BASE = "https://cli.qianwenai.com"
let QIANWEN_CS_DATA_BASE = "https://cs-data.qianwenai.com"
let QIANWEN_CLI_UA = "qianwen-cli/1.6.0"
let SOLO_COMMODITY = "sfm_tokenplansolo_public_cn"
let SOLO_ADDON_COMMODITY = "sfm_tokenplansoloaddon_public_cn"
let GITHUB_REPO = "FIONN191/happywan-studio"

// MARK: - Minimal POSIX Socket Local HTTP Proxy Server (supports large bodies & zero runtime deps)
final class LocalProxyServer {
    private var listenFD: Int32 = -1
    private(set) var port: UInt16 = 0
    private let queue = DispatchQueue(label: "studio.http.server", attributes: .concurrent)
    private let indexHTML: Data
    private let qrcodeJS: Data
    var onOpenLoginWindow: ((URL) -> Void)?
    var onCloseLoginWindow: (() -> Void)?

    init(indexHTML: Data, qrcodeJS: Data) {
        self.indexHTML = indexHTML
        self.qrcodeJS = qrcodeJS
    }

    func start(preferredPorts: [UInt16] = [18765, 18766, 18767, 0]) -> UInt16 {
        signal(SIGPIPE, SIG_IGN)
        for p in preferredPorts {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            if fd < 0 { continue }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = p.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

            let bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindRes == 0 && listen(fd, 64) == 0 {
                var boundAddr = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                withUnsafeMutablePointer(to: &boundAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        _ = getsockname(fd, $0, &len)
                    }
                }
                self.listenFD = fd
                self.port = UInt16(bigEndian: boundAddr.sin_port)
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.acceptLoop()
                }
                return self.port
            }
            close(fd)
        }
        return 0
    }

    private func acceptLoop() {
        while listenFD >= 0 {
            var clientAddr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &len)
                }
            }
            if clientFD < 0 { break }
            queue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func readRequest(fd: Int32) -> (method: String, target: String, headers: [String: String], body: Data)? {
        var buffer = Data()
        let chunk = UnsafeMutablePointer<UInt8>.allocate(capacity: 65536)
        defer { chunk.deallocate() }
        let sep = Data([0x0d, 0x0a, 0x0d, 0x0a])
        var headerEnd: Range<Data.Index>? = nil

        while headerEnd == nil {
            let n = recv(fd, chunk, 65536, 0)
            if n <= 0 { return nil }
            buffer.append(chunk, count: n)
            headerEnd = buffer.range(of: sep)
            if buffer.count > 1024 * 1024 && headerEnd == nil { return nil }
        }

        guard let range = headerEnd,
              let headStr = String(data: buffer[buffer.startIndex..<range.lowerBound], encoding: .utf8) else {
            return nil
        }

        let lines = headStr.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { return nil }
        let parts = reqLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        var body = Data(buffer[range.upperBound..<buffer.endIndex])
        while body.count < contentLength {
            let need = min(65536, contentLength - body.count)
            let n = recv(fd, chunk, need, 0)
            if n <= 0 { break }
            body.append(chunk, count: n)
        }
        if body.count > contentLength {
            body = Data(body.prefix(contentLength))
        }
        return (method, target, headers, body)
    }

    private func sendResponse(fd: Int32, status: Int, headers: [String: String], body: Data) {
        let statusText: String = {
            switch status {
            case 200: return "OK"
            case 206: return "Partial Content"
            case 400: return "Bad Request"
            case 401: return "Unauthorized"
            case 404: return "Not Found"
            case 416: return "Range Not Satisfiable"
            case 502: return "Bad Gateway"
            default: return "Status"
            }
        }()
        var head = "HTTP/1.1 \(status) \(statusText)\r\n"
        var hdrs = headers
        hdrs["Content-Length"] = "\(body.count)"
        hdrs["Connection"] = "close"
        for (k, v) in hdrs {
            head += "\(k): \(v)\r\n"
        }
        head += "\r\n"
        var out = head.data(using: .utf8) ?? Data()
        out.append(body)
        out.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < out.count {
                let n = Darwin.send(fd, base.advanced(by: sent), out.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private func sendJSON(fd: Int32, status: Int, obj: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        sendResponse(fd: fd, status: status, headers: ["Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"], body: data)
    }

    private func syncFetch(_ request: URLRequest) -> (status: Int, headers: [AnyHashable: Any], data: Data, error: Error?) {
        let sem = DispatchSemaphore(value: 0)
        var outStatus = 500
        var outHeaders: [AnyHashable: Any] = [:]
        var outData = Data()
        var outErr: Error?
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 300
        let session = URLSession(configuration: cfg)
        session.dataTask(with: request) { data, resp, err in
            if let http = resp as? HTTPURLResponse {
                outStatus = http.statusCode
                outHeaders = http.allHeaderFields
            }
            if let d = data { outData = d }
            outErr = err
            sem.signal()
        }.resume()
        sem.wait()
        session.finishTasksAndInvalidate()
        return (outStatus, outHeaders, outData, outErr)
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        guard let req = readRequest(fd: fd) else { return }
        guard let urlComps = URLComponents(string: "http://127.0.0.1\(req.target)") else {
            sendJSON(fd: fd, status: 400, obj: ["error": "Invalid URL"])
            return
        }
        let path = urlComps.path

        if req.method == "GET" && (path == "/" || path == "/index.html") {
            sendResponse(fd: fd, status: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: indexHTML)
            return
        }
        if req.method == "GET" && path == "/qrcode.min.js" {
            sendResponse(fd: fd, status: 200, headers: ["Content-Type": "application/javascript; charset=utf-8"], body: qrcodeJS)
            return
        }

        if req.method == "POST" && path == "/api/auth/init" {
            handleAuthInit(fd: fd)
            return
        }
        if req.method == "POST" && path == "/api/auth/poll" {
            handleAuthPoll(fd: fd, body: req.body)
            return
        }
        if req.method == "GET" && path == "/api/auth/quota" {
            handleAuthQuota(fd: fd, headers: req.headers)
            return
        }
        if req.method == "POST" && path == "/api/auth/open-login" {
            if let json = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
               let urlStr = json["url"] as? String,
               let targetURL = URL(string: urlStr),
               let host = targetURL.host?.lowercased(),
               (host.hasSuffix("qianwenai.com") || host.hasSuffix("aliyun.com")) {
                onOpenLoginWindow?(targetURL)
                sendJSON(fd: fd, status: 200, obj: ["supported": true, "opened": true])
            } else {
                sendJSON(fd: fd, status: 400, obj: ["supported": true, "error": "Invalid login URL"])
            }
            return
        }
        if req.method == "POST" && path == "/api/auth/close-login" {
            onCloseLoginWindow?()
            sendJSON(fd: fd, status: 200, obj: ["closed": true])
            return
        }

        if req.method == "POST" && (path == "/api/temp-upload" || path == "/api/oss-upload") {
            handleTempUpload(fd: fd, headers: req.headers, body: req.body)
            return
        }

        if req.method == "POST" && (path == "/api/video/submit" || path == "/api/image/generate") {
            guard let json = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
                  let innerBody = json["body"] else {
                sendJSON(fd: fd, status: 400, obj: ["error": "Invalid JSON payload"])
                return
            }
            let apiKey = (req.headers["x-api-key"] ?? (json["apiKey"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if apiKey.isEmpty {
                sendJSON(fd: fd, status: 401, obj: ["error": "Missing API Key"])
                return
            }
            let endpoint: String
            if path == "/api/video/submit" {
                endpoint = "\(TOKEN_PLAN_BASE)/api/v1/services/aigc/video-generation/video-synthesis"
            } else {
                let asyncMode = (json["asyncMode"] as? Bool) ?? false
                endpoint = asyncMode
                    ? "\(TOKEN_PLAN_BASE)/api/v1/services/aigc/image-generation/generation"
                    : "\(TOKEN_PLAN_BASE)/api/v1/services/aigc/multimodal-generation/generation"
            }
            var upstream = URLRequest(url: URL(string: endpoint)!)
            upstream.httpMethod = "POST"
            upstream.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            upstream.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if path == "/api/video/submit" || ((json["asyncMode"] as? Bool) == true) {
                upstream.setValue("enable", forHTTPHeaderField: "X-DashScope-Async")
            }
            if (json["hasOss"] as? Bool) == true {
                upstream.setValue("enable", forHTTPHeaderField: "X-DashScope-OssResourceResolve")
            }
            upstream.httpBody = try? JSONSerialization.data(withJSONObject: innerBody)
            let res = syncFetch(upstream)
            if let err = res.error {
                sendJSON(fd: fd, status: 502, obj: ["error": err.localizedDescription])
            } else {
                sendResponse(fd: fd, status: res.status, headers: ["Content-Type": "application/json; charset=utf-8"], body: res.data)
            }
            return
        }

        if req.method == "GET" && path == "/api/video/task" {
            let taskId = urlComps.queryItems?.first(where: { $0.name == "task_id" })?.value ?? ""
            let apiKey = (req.headers["x-api-key"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if taskId.isEmpty || apiKey.isEmpty {
                sendJSON(fd: fd, status: 400, obj: ["error": "Missing task_id or X-Api-Key"])
                return
            }
            let encoded = taskId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? taskId
            var upstream = URLRequest(url: URL(string: "\(TOKEN_PLAN_BASE)/api/v1/tasks/\(encoded)")!)
            upstream.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            let res = syncFetch(upstream)
            if let err = res.error {
                sendJSON(fd: fd, status: 502, obj: ["error": err.localizedDescription])
            } else {
                sendResponse(fd: fd, status: res.status, headers: ["Content-Type": "application/json; charset=utf-8"], body: res.data)
            }
            return
        }

        if req.method == "GET" && path == "/api/local/state" {
            handleGetLocalState(fd: fd)
            return
        }
        if req.method == "POST" && path == "/api/local/state" {
            handleSaveLocalState(fd: fd, body: req.body)
            return
        }
        if path == "/api/local/history" {
            if req.method == "GET" { handleGetLocalHistory(fd: fd); return }
            if req.method == "POST" { handleUpsertLocalHistory(fd: fd, body: req.body); return }
            if req.method == "DELETE" {
                let id = urlComps.queryItems?.first(where: { $0.name == "id" })?.value ?? ""
                handleDeleteLocalHistory(fd: fd, id: id)
                return
            }
        }
        if path == "/api/local/uploads" {
            if req.method == "GET" { handleGetLocalUploads(fd: fd); return }
            if req.method == "POST" { handleSaveLocalUpload(fd: fd, headers: req.headers, body: req.body); return }
            if req.method == "DELETE" {
                let id = urlComps.queryItems?.first(where: { $0.name == "id" })?.value ?? ""
                handleDeleteLocalUpload(fd: fd, id: id)
                return
            }
        }
        if req.method == "GET" && path == "/api/local/upload-file" {
            let id = urlComps.queryItems?.first(where: { $0.name == "id" })?.value ?? ""
            handleServeLocalUploadFile(fd: fd, id: id, headers: req.headers)
            return
        }
        if req.method == "POST" && path == "/api/local/cache-output" {
            handleCacheOutput(fd: fd, body: req.body)
            return
        }
        if req.method == "GET" && path == "/api/local/output-file" {
            let name = urlComps.queryItems?.first(where: { $0.name == "name" })?.value ?? ""
            let dl = urlComps.queryItems?.first(where: { $0.name == "download" })?.value == "1"
            let dlName = urlComps.queryItems?.first(where: { $0.name == "filename" })?.value ?? name
            handleServeLocalOutputFile(fd: fd, name: name, headers: req.headers, downloadName: dl ? dlName : nil)
            return
        }
        if req.method == "POST" && path == "/api/local/save-file" {
            handleSaveOutputWithDialog(fd: fd, body: req.body)
            return
        }
        if req.method == "POST" && path == "/api/local/reveal-file" {
            handleRevealLocalOutput(fd: fd, body: req.body)
            return
        }

        if req.method == "GET" && path == "/api/app/update-check" {
            handleUpdateCheck(fd: fd)
            return
        }
        if req.method == "POST" && path == "/api/app/update-install" {
            handleUpdateInstall(fd: fd, body: req.body)
            return
        }

        if req.method == "GET" && path == "/api/cli-quota" {
            handleCliQuota(fd: fd)
            return
        }

        if req.method == "GET" && path == "/api/download" {
            let target = urlComps.queryItems?.first(where: { $0.name == "url" })?.value ?? ""
            let name = urlComps.queryItems?.first(where: { $0.name == "name" })?.value ?? "output.mp4"
            guard let targetURL = URL(string: target), (target.hasPrefix("https://") || target.hasPrefix("http://")) else {
                sendJSON(fd: fd, status: 400, obj: ["error": "Invalid url"])
                return
            }
            let res = syncFetch(URLRequest(url: targetURL))
            if let err = res.error {
                sendJSON(fd: fd, status: 502, obj: ["error": err.localizedDescription])
                return
            }
            let ct = (res.headers["Content-Type"] as? String) ?? "application/octet-stream"
            sendResponse(fd: fd, status: res.status, headers: [
                "Content-Type": ct,
                "Content-Disposition": "attachment; filename=\"\(name)\""
            ], body: res.data)
            return
        }

        sendJSON(fd: fd, status: 404, obj: ["error": "Not found"])
    }

    private func parseMultipart(contentType: String, body: Data) -> (model: String, filename: String, fileMime: String, fileData: Data)? {
        guard let bRange = contentType.range(of: "boundary=") else { return nil }
        var boundary = String(contentType[bRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if let semi = boundary.firstIndex(of: ";") { boundary = String(boundary[..<semi]) }
        boundary = boundary.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        let sep = Data("--\(boundary)".utf8)
        let crlf2 = Data("\r\n\r\n".utf8)

        var model = "happywan"
        var filename = "upload.bin"
        var fileMime = "application/octet-stream"
        var fileData: Data?

        var searchStart = body.startIndex
        while let startRange = body.range(of: sep, in: searchStart..<body.endIndex) {
            let partStart = startRange.upperBound
            guard let nextRange = body.range(of: sep, in: partStart..<body.endIndex) else { break }
            searchStart = nextRange.lowerBound
            var part = Data(body[partStart..<nextRange.lowerBound])
            if part.starts(with: Data("\r\n".utf8)) { part = Data(part.dropFirst(2)) }
            if part.count >= 2 && part.suffix(2) == Data("\r\n".utf8) { part = Data(part.dropLast(2)) }
            guard let hEnd = part.range(of: crlf2),
                  let hStr = String(data: part[part.startIndex..<hEnd.lowerBound], encoding: .utf8) else { continue }
            let valData = Data(part[hEnd.upperBound..<part.endIndex])

            if hStr.contains("name=\"model\"") {
                model = (String(data: valData, encoding: .utf8) ?? "happywan").trimmingCharacters(in: .whitespacesAndNewlines)
            } else if hStr.contains("name=\"file\"") {
                if let fnMatch = hStr.range(of: "filename=\"([^\"]+)\"", options: .regularExpression) {
                    let sub = String(hStr[fnMatch])
                    filename = String(sub.dropFirst(10).dropLast(1))
                }
                for line in hStr.components(separatedBy: "\r\n") {
                    if line.lowercased().hasPrefix("content-type:") {
                        fileMime = line.dropFirst("content-type:".count).trimmingCharacters(in: .whitespaces)
                    }
                }
                fileData = valData
            }
        }
        guard let fd = fileData else { return nil }
        return (model, filename, fileMime, fd)
    }

    private func handleTempUpload(fd: Int32, headers: [String: String], body: Data) {
        let ct = headers["content-type"] ?? ""
        guard let parsed = parseMultipart(contentType: ct, body: body) else {
            sendJSON(fd: fd, status: 400, obj: ["error": "Failed to parse multipart file"])
            return
        }

        let safeName = parsed.filename.replacingOccurrences(of: "[^a-zA-Z0-9._-]", with: "_", options: .regularExpression)
        let boundary = "----HappyWanTmp\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        var formBody = Data()
        formBody.append(Data("--\(boundary)\r\n".utf8))
        formBody.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\n".utf8))
        formBody.append(Data("Content-Type: \(parsed.fileMime)\r\n\r\n".utf8))
        formBody.append(parsed.fileData)
        formBody.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: URL(string: "https://tmpfile.link/api/upload")!)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = formBody

        let res = syncFetch(req)
        if let err = res.error {
            sendJSON(fd: fd, status: 502, obj: ["error": "Temp upload error", "detail": err.localizedDescription])
            return
        }
        guard res.status >= 200 && res.status < 300,
              let obj = (try? JSONSerialization.jsonObject(with: res.data)) as? [String: Any],
              let dl = (obj["downloadLinkEncoded"] as? String) ?? (obj["downloadLink"] as? String) else {
            let txt = String(data: res.data, encoding: .utf8) ?? ""
            sendJSON(fd: fd, status: 502, obj: ["error": "Temp upload failed", "status": res.status, "detail": txt])
            return
        }
        sendJSON(fd: fd, status: 200, obj: ["url": dl])
    }

    private func base64URL(_ data: Data) -> String {
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func urlEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func handleAuthInit(fd: Int32) {
        let clientId = UUID().uuidString.lowercased()
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let codeVerifier = base64URL(Data(bytes))
        let digest = SHA256.hash(data: Data(codeVerifier.utf8))
        let codeChallenge = base64URL(Data(digest))

        let urlStr = "\(QIANWEN_AUTH_BASE)/cli/device/code?client_id=\(urlEncode(clientId))&code_challenge=\(urlEncode(codeChallenge))&code_challenge_method=S256"
        var req = URLRequest(url: URL(string: urlStr)!)
        req.httpMethod = "POST"
        req.setValue(QIANWEN_CLI_UA, forHTTPHeaderField: "User-Agent")

        let res = syncFetch(req)
        if let err = res.error {
            sendJSON(fd: fd, status: 502, obj: ["error": "授权初始化网络异常", "detail": err.localizedDescription])
            return
        }
        guard res.status >= 200 && res.status < 300,
              let root = (try? JSONSerialization.jsonObject(with: res.data)) as? [String: Any],
              (root["Success"] as? Bool) == true,
              let data = root["Data"] as? [String: Any],
              let token = data["Token"] as? String,
              let rawVerUrl = data["VerificationUrl"] as? String else {
            let txt = String(data: res.data, encoding: .utf8) ?? ""
            sendJSON(fd: fd, status: 502, obj: ["error": "发起千问授权失败", "detail": String(txt.prefix(300))])
            return
        }
        let verUrl = rawVerUrl.replacingOccurrences(of: "lang=en", with: "lang=zh-CN")
        let expiresIn = (data["ExpiresIn"] as? Int) ?? 300
        let interval = max(2, (data["Interval"] as? Int) ?? 2)
        sendJSON(fd: fd, status: 200, obj: [
            "token": token,
            "verificationUrl": verUrl,
            "expiresIn": expiresIn,
            "interval": interval,
            "clientId": clientId,
            "codeVerifier": codeVerifier,
            "isDesktop": true
        ])
    }

    private func handleAuthPoll(fd: Int32, body: Data) {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let token = json["token"] as? String,
              let clientId = json["clientId"] as? String else {
            sendJSON(fd: fd, status: 400, obj: ["error": "Missing token or clientId"])
            return
        }
        let codeVerifier = (json["codeVerifier"] as? String) ?? ""
        var urlStr = "\(QIANWEN_AUTH_BASE)/cli/device/token?client_id=\(urlEncode(clientId))&token=\(urlEncode(token))"
        if !codeVerifier.isEmpty { urlStr += "&code_verifier=\(urlEncode(codeVerifier))" }

        var req = URLRequest(url: URL(string: urlStr)!)
        req.httpMethod = "POST"
        req.setValue(QIANWEN_CLI_UA, forHTTPHeaderField: "User-Agent")
        let res = syncFetch(req)
        if let err = res.error {
            sendJSON(fd: fd, status: 502, obj: ["status": "error", "detail": err.localizedDescription])
            return
        }
        let txt = String(data: res.data, encoding: .utf8) ?? ""
        if res.status < 200 || res.status >= 300 {
            let lower = txt.lowercased()
            if lower.contains("expired") { sendJSON(fd: fd, status: 200, obj: ["status": "expired_token"]); return }
            if lower.contains("access_denied") { sendJSON(fd: fd, status: 200, obj: ["status": "access_denied"]); return }
            if lower.contains("slow_down") { sendJSON(fd: fd, status: 200, obj: ["status": "slow_down"]); return }
            sendJSON(fd: fd, status: 502, obj: ["status": "error", "detail": String(txt.prefix(300))])
            return
        }
        let root = ((try? JSONSerialization.jsonObject(with: res.data)) as? [String: Any]) ?? [:]
        let dataObj = (root["Data"] as? [String: Any]) ?? [:]
        let rawStatus = ((dataObj["Status"] as? String) ?? (root["status"] as? String) ?? "authorization_pending").lowercased()
        if rawStatus != "complete" {
            sendJSON(fd: fd, status: 200, obj: ["status": rawStatus])
            return
        }
        onCloseLoginWindow?()

        let cp = dataObj["Credentials"] as? [String: Any]
        let cs = root["credentials"] as? [String: Any]
        let accessToken = (cp?["AccessToken"] as? String) ?? (cs?["access_token"] as? String) ?? ""
        let refreshToken = (cp?["RefreshToken"] as? String) ?? (cs?["refresh_token"] as? String) ?? ""
        let expiresAt = (cp?["ExpireTime"] as? String) ?? (cs?["expire_time"] as? String) ?? ""
        var userOut: [String: Any] = ["email": "", "aliyunId": ""]
        if let up = cp?["User"] as? [String: Any] {
            userOut["id"] = up["Id"] ?? ""
            userOut["email"] = (up["Email"] as? String) ?? ""
            userOut["aliyunId"] = (up["AliyunId"] as? String) ?? (up["Organization"] as? String) ?? ""
        } else if let us = cs?["user"] as? [String: Any] {
            userOut["id"] = us["id"] ?? ""
            userOut["email"] = (us["email"] as? String) ?? ""
            userOut["aliyunId"] = (us["aliyunId"] as? String) ?? (us["organization"] as? String) ?? ""
        }
        let credsObj: [String: Any] = [
            "accessToken": accessToken,
            "refreshToken": refreshToken,
            "expiresAt": expiresAt,
            "user": userOut
        ]
        if !accessToken.isEmpty {
            _ = mergeAndWritePersistentState(["authState": credsObj])
        }
        sendJSON(fd: fd, status: 200, obj: [
            "status": "complete",
            "credentials": credsObj
        ])
    }

    private func callCsData(cliToken: String, apiName: String, dataObj: [String: Any]) -> (data: [String: Any]?, notLogined: Bool) {
        let qs = "action=BroadScopeAspnGateway&product=sfm_bailian&api=\(urlEncode(apiName))"
        guard let url = URL(string: "\(QIANWEN_CS_DATA_BASE)/cli/api.json?\(qs)") else { return (nil, false) }
        var innerData = dataObj
        innerData["cornerstoneParam"] = [
            "protocol": "V2",
            "console": "ONE_CONSOLE",
            "productCode": "p_efm",
            "switchUserType": 3,
            "consoleSite": "QIANWENAI"
        ]
        let paramsObj: [String: Any] = ["Api": apiName, "V": "1.0", "Data": innerData]
        guard let paramsData = try? JSONSerialization.data(withJSONObject: paramsObj),
              let paramsStr = String(data: paramsData, encoding: .utf8) else { return (nil, false) }
        let formStr = "params=\(urlEncode(paramsStr))&region=cn-beijing"

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue(QIANWEN_CLI_UA, forHTTPHeaderField: "User-Agent")
        if !cliToken.isEmpty {
            req.setValue("Bearer \(cliToken)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = Data(formStr.utf8)

        let res = syncFetch(req)
        guard let root = (try? JSONSerialization.jsonObject(with: res.data)) as? [String: Any],
              let gw = root["data"] as? [String: Any] else { return (nil, false) }
        if (gw["errorCode"] as? String) == "BailianGateway.Login.NotLogined" {
            return (nil, true)
        }
        let dataV2 = gw["DataV2"] as? [String: Any]
        let biz = dataV2?["data"] as? [String: Any]
        return (biz?["data"] as? [String: Any], false)
    }

    private func handleAuthQuota(fd: Int32, headers: [String: String]) {
        let accessToken = (headers["x-qianwen-token"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if accessToken.isEmpty {
            sendJSON(fd: fd, status: 401, obj: ["ok": false, "needRelogin": true, "error": "未登录千问账号"])
            return
        }
        var tokReq = URLRequest(url: URL(string: "\(QIANWEN_API_BASE)/data/v2/api.json")!)
        tokReq.httpMethod = "POST"
        tokReq.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        tokReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        tokReq.setValue(QIANWEN_CLI_UA, forHTTPHeaderField: "User-Agent")
        let tokPayload: [String: Any] = [
            "product": "ModelStudioRegional",
            "action": "GenerateCLIAccessToken",
            "region": "cn-beijing",
            "version": "2026-02-10",
            "params": [:]
        ]
        tokReq.httpBody = try? JSONSerialization.data(withJSONObject: tokPayload)
        let tokRes = syncFetch(tokReq)
        guard tokRes.status >= 200 && tokRes.status < 300,
              let tokRoot = (try? JSONSerialization.jsonObject(with: tokRes.data)) as? [String: Any],
              let tokData = tokRoot["data"] as? [String: Any],
              let cliToken = tokData["cliAccessToken"] as? String, !cliToken.isEmpty else {
            sendJSON(fd: fd, status: 401, obj: ["ok": false, "needRelogin": true, "error": "登录态已过期，请重新扫码登录"])
            return
        }

        let subRes = callCsData(cliToken: cliToken, apiName: "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/subscription", dataObj: ["commodityCode": SOLO_COMMODITY])
        if subRes.notLogined {
            sendJSON(fd: fd, status: 401, obj: ["ok": false, "needRelogin": true, "error": "会话已失效，请重新扫码登录"])
            return
        }
        let qcfgRes = callCsData(cliToken: cliToken, apiName: "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/quota-config", dataObj: [:])
        let usageRes = callCsData(cliToken: cliToken, apiName: "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/usage", dataObj: [:])

        guard let sub = subRes.data, (sub["status"] as? String) == "VALID" else {
            sendJSON(fd: fd, status: 200, obj: ["ok": true, "subscribed": false, "error": "当前账号未检测到生效中的个人版 Token Plan 订阅"])
            return
        }
        let plan = (sub["specCode"] as? String) ?? "lite"
        let tierCfg = (qcfgRes.data?[plan] as? [String: Any]) ?? [:]
        var cycle = "monthly"
        var usedRatio: Double = 0
        var resetTime: Any = sub["endTime"] ?? NSNull()
        if let u = usageRes.data {
            if let mp = u["per1MonthPercentage"] as? Double {
                cycle = "monthly"; usedRatio = mp
                if let rt = u["per1MonthResetTime"] { resetTime = rt }
            } else if let wp = u["per1WeekPercentage"] as? Double {
                cycle = "weekly"; usedRatio = wp
                if let rt = u["per1WeekResetTime"] { resetTime = rt }
            }
        }
        let fallbackTotals: [String: Double] = ["lite": 20000, "essential": 45000, "standard": 80000, "pro": 200000]
        let totalCredits = (tierCfg[cycle] as? Double) ?? (tierCfg["monthly"] as? Double) ?? fallbackTotals[plan] ?? 20000
        let clamped = min(1.0, max(0.0, usedRatio))
        let usedCredits = Int(round(totalCredits * clamped))
        let remainingCredits = max(0, Int(round(totalCredits * (1.0 - clamped))))
        let usedPct = Double(round(clamped * 10000) / 100.0)
        let remainingPct = Double(round((1.0 - clamped) * 10000) / 100.0)

        sendJSON(fd: fd, status: 200, obj: [
            "ok": true,
            "subscribed": true,
            "plan": plan,
            "cycle": cycle,
            "totalCredits": Int(totalCredits),
            "usedCredits": usedCredits,
            "remainingCredits": remainingCredits,
            "usedPct": usedPct,
            "remainingPct": remainingPct,
            "resetTime": resetTime,
            "endAt": sub["endTime"] ?? NSNull(),
            "remainingDays": sub["remainingDays"] ?? NSNull(),
            "autoRenew": (sub["autoRenewFlag"] as? Bool) ?? false
        ])
    }

    private func handleCliQuota(fd: Int32) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "/opt/homebrew/bin/qianwen",
            "/usr/local/bin/qianwen",
            "\(home)/.local/bin/qianwen",
            "\(home)/.local/node/bin/qianwen",
            "\(home)/.npm-global/bin/qianwen"
        ]
        let fm = FileManager.default
        guard let binPath = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            sendJSON(fd: fd, status: 200, obj: [
                "available": false,
                "reason": "cli_not_installed",
                "hint": "本机未安装 qianwen CLI；可直接点上方按钮打开千问工作台核对真实 Credits 并填入。"
            ])
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binPath)
        proc.arguments = ["subscription", "tokenplan", "list", "--edition", "individual", "--format", "json"]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(home)/.local/bin:\(home)/.local/node/bin:/usr/bin:/bin"
        proc.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            sendJSON(fd: fd, status: 200, obj: ["available": false, "reason": "exec_failed", "hint": error.localizedDescription])
            return
        }

        let deadline = Date().addingTimeInterval(10.0)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            proc.terminate()
            sendJSON(fd: fd, status: 200, obj: ["available": true, "authenticated": false, "hint": "qianwen CLI 查询超时，请稍后重试或直接打开工作台核对。"])
            return
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        guard proc.terminationStatus == 0,
              let root = (try? JSONSerialization.jsonObject(with: outData)) as? [String: Any] else {
            let errTxt = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            sendJSON(fd: fd, status: 200, obj: [
                "available": true,
                "authenticated": false,
                "hint": "qianwen CLI 调用未返回有效数据（请确认已在终端执行 qianwen auth login）。\(errTxt.prefix(160))"
            ])
            return
        }

        let authed = (root["authenticated"] as? Bool) ?? false
        if !authed {
            sendJSON(fd: fd, status: 200, obj: [
                "available": true,
                "authenticated": false,
                "hint": "已检测到 qianwen CLI，但尚未登录；请在终端运行 qianwen auth login 后再点击同步。"
            ])
            return
        }

        let sections = (root["sections"] as? [[String: Any]]) ?? []
        guard let sec = sections.first(where: { ($0["edition"] as? String) == "individual" }) ?? sections.first else {
            sendJSON(fd: fd, status: 200, obj: ["available": true, "authenticated": true, "active": false, "hint": "未在 CLI 返回中找到个人版 Token Plan 订阅信息。"])
            return
        }

        let status = (sec["subscriptionStatus"] as? String) ?? ""
        let currentPlan = (sec["currentPlan"] as? String) ?? "lite"
        let details = (sec["currentPlanDetails"] as? [String: Any]) ?? [:]
        let remainingPct = (details["remainingPct"] as? Double) ?? -1
        let usedPct = (details["usedPct"] as? Double) ?? -1
        let endAt = (details["endAt"] as? String) ?? ""
        let plans = (sec["plans"] as? [[String: Any]]) ?? []
        var totalCredits: Double = 0
        if let matched = plans.first(where: { ($0["tier"] as? String) == currentPlan }),
           let windows = matched["quotaWindows"] as? [[String: Any]],
           let win = windows.first {
            if let s = win["totalCredits"] as? String, let v = Double(s) { totalCredits = v }
            else if let v = win["totalCredits"] as? Double { totalCredits = v }
            else if let v = win["totalCredits"] as? Int { totalCredits = Double(v) }
        }
        let remainingCredits = (totalCredits > 0 && remainingPct >= 0) ? round(totalCredits * remainingPct / 100.0) : -1

        sendJSON(fd: fd, status: 200, obj: [
            "available": true,
            "authenticated": true,
            "active": status == "active",
            "plan": currentPlan,
            "totalCredits": totalCredits,
            "remainingCredits": remainingCredits,
            "usedPct": usedPct,
            "remainingPct": remainingPct,
            "endAt": endAt
        ])
    }

    private let stateLock = NSLock()

    private func persistentStateFileURL() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent("Library/Application Support/QianwenMultimodalStudio", isDirectory: true)
            .appendingPathComponent("state.json")
    }

    private func readSqliteKeyValue(dbPath: String, key: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [dbPath, "SELECT hex(value) FROM ItemTable WHERE key='\(key)' LIMIT 1;"]
        let outPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = Pipe()
        do {
            try p.run()
            p.waitUntilExit()
        } catch {
            return nil
        }
        guard p.terminationStatus == 0 else { return nil }
        let hexStr = (String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hexStr.isEmpty && hexStr.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hexStr.count / 2)
        var idx = hexStr.startIndex
        while idx < hexStr.endIndex {
            let next = hexStr.index(idx, offsetBy: 2)
            if let b = UInt8(hexStr[idx..<next], radix: 16) {
                bytes.append(b)
            } else {
                return nil
            }
            idx = next
        }
        // WebKit LocalStorage stores values as UTF-16LE (or UTF-8)
        if let s16 = String(data: Data(bytes), encoding: .utf16LittleEndian), !s16.contains("\0") {
            return s16
        }
        return String(data: Data(bytes), encoding: .utf8)
    }

    private func migrateLegacyWebKitStateIfNeeded(_ existing: [String: Any]) -> [String: Any] {
        var state = existing
        let needKey = (state["apiKey"] as? String)?.isEmpty ?? true
        let needAuth = state["authState"] == nil || state["authState"] is NSNull
        let needQuota = state["quotaState"] == nil || state["quotaState"] is NSNull
        guard needKey || needAuth || needQuota else { return state }

        let fm = FileManager.default
        let baseDir = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/WebKit/com.qianwen.happywan-studio/WebsiteData/Default")
        guard let enumerator = fm.enumerator(at: baseDir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return state
        }
        var dbs: [(path: String, mtime: Date)] = []
        for case let fileURL as URL in enumerator {
            if fileURL.lastPathComponent == "localstorage.sqlite3" {
                let mtime = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
                dbs.append((fileURL.path, mtime))
            }
        }
        // Newest WebKit origin first so freshest login/quota wins, while still picking up apiKey from older origin
        dbs.sort { $0.mtime > $1.mtime }
        var changed = false
        for db in dbs {
            if (state["apiKey"] as? String)?.isEmpty ?? true {
                if let k = readSqliteKeyValue(dbPath: db.path, key: "hw_token_plan_key")?.trimmingCharacters(in: .whitespacesAndNewlines),
                   k.hasPrefix("sk-sp-") {
                    state["apiKey"] = k
                    changed = true
                }
            }
            if state["authState"] == nil || state["authState"] is NSNull {
                if let raw = readSqliteKeyValue(dbPath: db.path, key: "hw_qianwen_auth_v1"),
                   let d = raw.data(using: .utf8),
                   let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                   let tok = obj["accessToken"] as? String, !tok.isEmpty {
                    state["authState"] = obj
                    changed = true
                }
            }
            if state["quotaState"] == nil || state["quotaState"] is NSNull {
                if let raw = readSqliteKeyValue(dbPath: db.path, key: "hw_quota_state_v1"),
                   let d = raw.data(using: .utf8),
                   let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                    state["quotaState"] = obj
                    changed = true
                }
            }
        }
        if changed {
            writePersistentStateUnlocked(state)
        }
        return state
    }

    private func readPersistentStateUnlocked() -> [String: Any] {
        let url = persistentStateFileURL()
        var state: [String: Any] = [:]
        if let data = try? Data(contentsOf: url),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            state = obj
        }
        return migrateLegacyWebKitStateIfNeeded(state)
    }

    private func writePersistentStateUnlocked(_ state: [String: Any]) {
        let url = persistentStateFileURL()
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted]) {
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    private func mergeAndWritePersistentState(_ patch: [String: Any]) -> [String: Any] {
        stateLock.lock()
        defer { stateLock.unlock() }
        var state = readPersistentStateUnlocked()
        for (k, v) in patch {
            if v is NSNull {
                state.removeValue(forKey: k)
            } else {
                state[k] = v
            }
        }
        state["updatedAt"] = Int(Date().timeIntervalSince1970 * 1000)
        writePersistentStateUnlocked(state)
        return state
    }

    private func handleGetLocalState(fd: Int32) {
        stateLock.lock()
        let state = readPersistentStateUnlocked()
        stateLock.unlock()
        sendJSON(fd: fd, status: 200, obj: [
            "supported": true,
            "port": Int(self.port),
            "path": persistentStateFileURL().path,
            "state": state
        ])
    }

    private func handleSaveLocalState(fd: Int32, body: Data) {
        guard let patch = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, obj: ["ok": false, "error": "Invalid JSON body"])
            return
        }
        var allowedPatch: [String: Any] = [:]
        for key in ["apiKey", "authState", "quotaState"] {
            if let v = patch[key] {
                allowedPatch[key] = v
            }
        }
        let merged = mergeAndWritePersistentState(allowedPatch)
        sendJSON(fd: fd, status: 200, obj: ["ok": true, "state": merged])
    }

    // MARK: - Permanent Local History, Uploads & Cached Outputs
    private func studioDataDir() -> URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/QianwenMultimodalStudio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func readJSONArrayUnlocked(_ url: URL) -> [[String: Any]] {
        guard let data = try? Data(contentsOf: url),
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            return []
        }
        return arr
    }

    private func writeJSONArrayUnlocked(_ url: URL, items: [[String: Any]]) {
        if let data = try? JSONSerialization.data(withJSONObject: items, options: [.prettyPrinted]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func mimeForFileName(_ name: String, fallback: String = "application/octet-stream") -> String {
        let lower = name.lowercased()
        if lower.hasSuffix(".mp4") { return "video/mp4" }
        if lower.hasSuffix(".mov") { return "video/quicktime" }
        if lower.hasSuffix(".webm") { return "video/webm" }
        if lower.hasSuffix(".png") { return "image/png" }
        if lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") { return "image/jpeg" }
        if lower.hasSuffix(".webp") { return "image/webp" }
        if lower.hasSuffix(".gif") { return "image/gif" }
        if lower.hasSuffix(".mp3") { return "audio/mpeg" }
        if lower.hasSuffix(".wav") { return "audio/wav" }
        if lower.hasSuffix(".m4a") { return "audio/mp4" }
        return fallback
    }

    private func sendFileWithRange(fd: Int32, fileURL: URL, contentType: String, headers: [String: String], downloadName: String? = nil) {
        guard let data = try? Data(contentsOf: fileURL) else {
            sendJSON(fd: fd, status: 404, obj: ["error": "File not found"])
            return
        }
        let total = data.count
        var respHeaders: [String: String] = [
            "Content-Type": contentType,
            "Accept-Ranges": "bytes",
            "Cache-Control": "private, max-age=3600"
        ]
        if let dn = downloadName, !dn.isEmpty {
            respHeaders["Content-Disposition"] = "attachment; filename=\"\(dn)\""
        }
        if let rangeHdr = headers["range"], rangeHdr.lowercased().hasPrefix("bytes="), total > 0 {
            let spec = String(rangeHdr.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
            let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 2 {
                let start = Int(parts[0]) ?? 0
                let end = parts[1].isEmpty ? (total - 1) : min(total - 1, Int(parts[1]) ?? (total - 1))
                if start >= 0 && start <= end && start < total {
                    let slice = data.subdata(in: start..<(end + 1))
                    respHeaders["Content-Range"] = "bytes \(start)-\(end)/\(total)"
                    sendResponse(fd: fd, status: 206, headers: respHeaders, body: slice)
                    return
                }
            }
            respHeaders["Content-Range"] = "bytes */\(total)"
            sendResponse(fd: fd, status: 416, headers: respHeaders, body: Data())
            return
        }
        sendResponse(fd: fd, status: 200, headers: respHeaders, body: data)
    }

    private func handleGetLocalHistory(fd: Int32) {
        stateLock.lock()
        let url = studioDataDir().appendingPathComponent("history.json")
        let items = readJSONArrayUnlocked(url)
        stateLock.unlock()
        sendJSON(fd: fd, status: 200, obj: ["supported": true, "items": items])
    }

    private func handleUpsertLocalHistory(fd: Int32, body: Data) {
        guard let item = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let id = item["id"] as? String, !id.isEmpty else {
            sendJSON(fd: fd, status: 400, obj: ["ok": false, "error": "Missing history item id"])
            return
        }
        stateLock.lock()
        let url = studioDataDir().appendingPathComponent("history.json")
        var items = readJSONArrayUnlocked(url)
        if let idx = items.firstIndex(where: { ($0["id"] as? String) == id }) {
            items[idx] = item
        } else {
            items.insert(item, at: 0)
        }
        items.sort {
            let a = ($0["createdAt"] as? Double) ?? Double(($0["createdAt"] as? Int) ?? 0)
            let b = ($1["createdAt"] as? Double) ?? Double(($1["createdAt"] as? Int) ?? 0)
            return a > b
        }
        writeJSONArrayUnlocked(url, items: items)
        stateLock.unlock()
        sendJSON(fd: fd, status: 200, obj: ["ok": true])
    }

    private func handleDeleteLocalHistory(fd: Int32, id: String) {
        guard !id.isEmpty else {
            sendJSON(fd: fd, status: 400, obj: ["ok": false, "error": "Missing id"])
            return
        }
        stateLock.lock()
        let url = studioDataDir().appendingPathComponent("history.json")
        var items = readJSONArrayUnlocked(url)
        items.removeAll { ($0["id"] as? String) == id }
        writeJSONArrayUnlocked(url, items: items)
        stateLock.unlock()
        sendJSON(fd: fd, status: 200, obj: ["ok": true])
    }

    private func parseMultipartFields(contentType: String, body: Data) -> (fields: [String: String], filename: String, fileMime: String, fileData: Data?)? {
        guard let bRange = contentType.range(of: "boundary=") else { return nil }
        var boundary = String(contentType[bRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if let semi = boundary.firstIndex(of: ";") { boundary = String(boundary[..<semi]) }
        boundary = boundary.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        let sep = Data("--\(boundary)".utf8)
        let crlf2 = Data("\r\n\r\n".utf8)

        var fields: [String: String] = [:]
        var filename = "upload.bin"
        var fileMime = "application/octet-stream"
        var fileData: Data?

        var searchStart = body.startIndex
        while let startRange = body.range(of: sep, in: searchStart..<body.endIndex) {
            let partStart = startRange.upperBound
            guard let nextRange = body.range(of: sep, in: partStart..<body.endIndex) else { break }
            searchStart = nextRange.lowerBound
            var part = Data(body[partStart..<nextRange.lowerBound])
            if part.starts(with: Data("\r\n".utf8)) { part = Data(part.dropFirst(2)) }
            if part.count >= 2 && part.suffix(2) == Data("\r\n".utf8) { part = Data(part.dropLast(2)) }
            guard let hEnd = part.range(of: crlf2),
                  let hStr = String(data: part[part.startIndex..<hEnd.lowerBound], encoding: .utf8) else { continue }
            let valData = Data(part[hEnd.upperBound..<part.endIndex])

            var fieldName = ""
            if let nm = hStr.range(of: "name=\"([^\"]+)\"", options: .regularExpression) {
                let sub = String(hStr[nm])
                fieldName = String(sub.dropFirst(6).dropLast(1))
            }
            if fieldName == "file" {
                if let fnMatch = hStr.range(of: "filename=\"([^\"]+)\"", options: .regularExpression) {
                    let sub = String(hStr[fnMatch])
                    filename = String(sub.dropFirst(10).dropLast(1))
                }
                for line in hStr.components(separatedBy: "\r\n") {
                    if line.lowercased().hasPrefix("content-type:") {
                        fileMime = line.dropFirst("content-type:".count).trimmingCharacters(in: .whitespaces)
                    }
                }
                fileData = valData
            } else if !fieldName.isEmpty {
                fields[fieldName] = String(data: valData, encoding: .utf8) ?? ""
            }
        }
        return (fields, filename, fileMime, fileData)
    }

    private func handleGetLocalUploads(fd: Int32) {
        stateLock.lock()
        let url = studioDataDir().appendingPathComponent("uploads.json")
        let items = readJSONArrayUnlocked(url)
        stateLock.unlock()
        sendJSON(fd: fd, status: 200, obj: ["supported": true, "items": items])
    }

    private func handleSaveLocalUpload(fd: Int32, headers: [String: String], body: Data) {
        let ct = headers["content-type"] ?? ""
        guard let parsed = parseMultipartFields(contentType: ct, body: body),
              let fileData = parsed.fileData else {
            sendJSON(fd: fd, status: 400, obj: ["ok": false, "error": "Missing multipart file"])
            return
        }
        let rawId = (parsed.fields["id"] ?? "up_\(Int(Date().timeIntervalSince1970 * 1000))")
            .replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "_", options: .regularExpression)
        let name = parsed.fields["name"] ?? parsed.filename
        let kind = parsed.fields["kind"] ?? "image"
        let mime = parsed.fields["mime"] ?? parsed.fileMime
        let createdAt = Int(parsed.fields["createdAt"] ?? "") ?? Int(Date().timeIntervalSince1970 * 1000)

        let origExt = (name as NSString).pathExtension.lowercased().replacingOccurrences(of: "[^a-z0-9]", with: "", options: .regularExpression)
        let ext = !origExt.isEmpty ? ".\(origExt)" : (kind == "video" ? ".mp4" : kind == "audio" ? ".mp3" : ".png")
        let fileName = "\(rawId)\(ext)"

        let uploadsDir = studioDataDir().appendingPathComponent("uploads", isDirectory: true)
        try? FileManager.default.createDirectory(at: uploadsDir, withIntermediateDirectories: true)
        let fileURL = uploadsDir.appendingPathComponent(fileName)
        do {
            try fileData.write(to: fileURL, options: .atomic)
        } catch {
            sendJSON(fd: fd, status: 500, obj: ["ok": false, "error": error.localizedDescription])
            return
        }

        let item: [String: Any] = [
            "id": rawId,
            "name": name,
            "kind": kind,
            "mime": mime,
            "size": fileData.count,
            "fileName": fileName,
            "createdAt": createdAt
        ]
        stateLock.lock()
        let idxURL = studioDataDir().appendingPathComponent("uploads.json")
        var items = readJSONArrayUnlocked(idxURL)
        if let idx = items.firstIndex(where: { ($0["id"] as? String) == rawId }) {
            items[idx] = item
        } else {
            items.insert(item, at: 0)
        }
        writeJSONArrayUnlocked(idxURL, items: items)
        stateLock.unlock()
        sendJSON(fd: fd, status: 200, obj: ["ok": true, "item": item])
    }

    private func handleDeleteLocalUpload(fd: Int32, id: String) {
        guard !id.isEmpty else {
            sendJSON(fd: fd, status: 400, obj: ["ok": false, "error": "Missing id"])
            return
        }
        stateLock.lock()
        let idxURL = studioDataDir().appendingPathComponent("uploads.json")
        var items = readJSONArrayUnlocked(idxURL)
        var fileToDelete: String?
        if let found = items.first(where: { ($0["id"] as? String) == id }) {
            fileToDelete = found["fileName"] as? String
        }
        items.removeAll { ($0["id"] as? String) == id }
        writeJSONArrayUnlocked(idxURL, items: items)
        stateLock.unlock()
        if let fn = fileToDelete, !fn.contains("/") && !fn.contains("..") {
            let fp = studioDataDir().appendingPathComponent("uploads").appendingPathComponent(fn)
            try? FileManager.default.removeItem(at: fp)
        }
        sendJSON(fd: fd, status: 200, obj: ["ok": true])
    }

    private func handleServeLocalUploadFile(fd: Int32, id: String, headers: [String: String]) {
        guard !id.isEmpty else {
            sendJSON(fd: fd, status: 400, obj: ["error": "Missing id"])
            return
        }
        stateLock.lock()
        let items = readJSONArrayUnlocked(studioDataDir().appendingPathComponent("uploads.json"))
        stateLock.unlock()
        guard let item = items.first(where: { ($0["id"] as? String) == id }),
              let fn = item["fileName"] as? String, !fn.contains("/") && !fn.contains("..") else {
            sendJSON(fd: fd, status: 404, obj: ["error": "Upload not found"])
            return
        }
        let fp = studioDataDir().appendingPathComponent("uploads").appendingPathComponent(fn)
        let mime = (item["mime"] as? String) ?? mimeForFileName(fn)
        sendFileWithRange(fd: fd, fileURL: fp, contentType: mime, headers: headers)
    }

    private func handleCacheOutput(fd: Int32, body: Data) {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let rawTaskId = json["taskId"] as? String, !rawTaskId.isEmpty,
              let urls = json["urls"] as? [String], !urls.isEmpty else {
            sendJSON(fd: fd, status: 400, obj: ["ok": false, "error": "Invalid payload"])
            return
        }
        let kind = (json["kind"] as? String) ?? "video"
        let safeTask = rawTaskId.replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "_", options: .regularExpression)
        let outDir = studioDataDir().appendingPathComponent("outputs", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        var localUrls: [String] = []
        for (i, uStr) in urls.enumerated() {
            guard let u = URL(string: uStr), (uStr.hasPrefix("https://") || uStr.hasPrefix("http://")) else { continue }
            let ext = kind == "image" ? "png" : "mp4"
            let fname = urls.count == 1 ? "\(safeTask).\(ext)" : "\(safeTask)_\(i + 1).\(ext)"
            let fp = outDir.appendingPathComponent(fname)
            if FileManager.default.fileExists(atPath: fp.path) {
                localUrls.append("/api/local/output-file?name=\(urlEncode(fname))")
                continue
            }
            let res = syncFetch(URLRequest(url: u))
            if res.error == nil && res.status >= 200 && res.status < 300 && res.data.count > 1024 {
                if (try? res.data.write(to: fp, options: .atomic)) != nil {
                    localUrls.append("/api/local/output-file?name=\(urlEncode(fname))")
                }
            }
        }
        sendJSON(fd: fd, status: 200, obj: ["ok": !localUrls.isEmpty, "localUrls": localUrls])
    }

    private func handleServeLocalOutputFile(fd: Int32, name: String, headers: [String: String], downloadName: String? = nil) {
        guard !name.isEmpty && !name.contains("/") && !name.contains("..") else {
            sendJSON(fd: fd, status: 400, obj: ["error": "Invalid output filename"])
            return
        }
        let fp = studioDataDir().appendingPathComponent("outputs").appendingPathComponent(name)
        sendFileWithRange(fd: fd, fileURL: fp, contentType: mimeForFileName(name), headers: headers, downloadName: downloadName)
    }

    var onChooseSaveURL: ((String) -> URL?)?

    private func handleSaveOutputWithDialog(fd: Int32, body: Data) {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, obj: ["ok": false, "error": "Invalid JSON"])
            return
        }
        let localName = (json["localOutputName"] as? String) ?? ""
        let remoteUrl = (json["remoteUrl"] as? String) ?? ""
        let suggested = ((json["suggestedName"] as? String) ?? (localName.isEmpty ? "output.mp4" : localName))
            .replacingOccurrences(of: "[/:]", with: "_", options: .regularExpression)

        var sourceData: Data?
        var sourceFileURL: URL?
        if !localName.isEmpty && !localName.contains("/") && !localName.contains("..") {
            let fp = studioDataDir().appendingPathComponent("outputs").appendingPathComponent(localName)
            if FileManager.default.fileExists(atPath: fp.path) {
                sourceFileURL = fp
            }
        }
        if sourceFileURL == nil {
            guard let u = URL(string: remoteUrl), (remoteUrl.hasPrefix("https://") || remoteUrl.hasPrefix("http://")) else {
                sendJSON(fd: fd, status: 404, obj: ["ok": false, "error": "本地缓存不存在且无有效下载链接"])
                return
            }
            let res = syncFetch(URLRequest(url: u))
            if let err = res.error {
                sendJSON(fd: fd, status: 502, obj: ["ok": false, "error": "远端下载失败: \(err.localizedDescription)"])
                return
            }
            guard res.status >= 200 && res.status < 300 && !res.data.isEmpty else {
                sendJSON(fd: fd, status: 502, obj: ["ok": false, "error": "远端成片链接已失效或无法访问（HTTP \(res.status)，千问临时 URL 超过 24 小时会自动过期）"])
                return
            }
            sourceData = res.data
        }

        guard let chooser = onChooseSaveURL else {
            sendJSON(fd: fd, status: 500, obj: ["ok": false, "error": "保存面板不可用"])
            return
        }
        guard let destURL = chooser(suggested) else {
            sendJSON(fd: fd, status: 200, obj: ["ok": false, "canceled": true])
            return
        }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            if let src = sourceFileURL {
                try fm.copyItem(at: src, to: destURL)
            } else if let data = sourceData {
                try data.write(to: destURL, options: .atomic)
            }
            sendJSON(fd: fd, status: 200, obj: ["ok": true, "savedPath": destURL.path])
        } catch {
            sendJSON(fd: fd, status: 500, obj: ["ok": false, "error": "写入文件失败: \(error.localizedDescription)"])
        }
    }

    private func handleRevealLocalOutput(fd: Int32, body: Data) {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let name = json["localOutputName"] as? String,
              !name.isEmpty && !name.contains("/") && !name.contains("..") else {
            sendJSON(fd: fd, status: 400, obj: ["ok": false, "error": "Invalid filename"])
            return
        }
        let fp = studioDataDir().appendingPathComponent("outputs").appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: fp.path) else {
            sendJSON(fd: fd, status: 404, obj: ["ok": false, "error": "本地缓存文件不存在"])
            return
        }
        DispatchQueue.main.async {
            NSWorkspace.shared.activateFileViewerSelecting([fp])
        }
        sendJSON(fd: fd, status: 200, obj: ["ok": true, "path": fp.path])
    }

    private func currentAppVersion() -> String {
        return (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }

    private func compareSemver(_ a: String, _ b: String) -> Int {
        func parts(_ s: String) -> [Int] {
            let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "^[vV]", with: "", options: .regularExpression)
                .split(separator: "-").first.map(String.init) ?? "0"
            return clean.split(separator: ".").map { Int($0) ?? 0 }
        }
        let pa = parts(a), pb = parts(b)
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va < vb ? -1 : 1 }
        }
        return 0
    }

    private func handleUpdateCheck(fd: Int32) {
        let curVer = currentAppVersion()
        guard let url = URL(string: "https://api.github.com/repos/\(GITHUB_REPO)/releases/latest") else {
            sendJSON(fd: fd, status: 500, obj: ["supported": true, "currentVersion": curVer, "hasUpdate": false, "error": "Invalid repo URL"])
            return
        }
        var req = URLRequest(url: url)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("QianwenMultimodalStudio/\(curVer)", forHTTPHeaderField: "User-Agent")
        let res = syncFetch(req)
        if let err = res.error {
            sendJSON(fd: fd, status: 200, obj: [
                "supported": true,
                "repo": GITHUB_REPO,
                "currentVersion": curVer,
                "hasUpdate": false,
                "error": "检查更新失败: \(err.localizedDescription)"
            ])
            return
        }
        if res.status == 404 {
            sendJSON(fd: fd, status: 200, obj: [
                "supported": true,
                "repo": GITHUB_REPO,
                "currentVersion": curVer,
                "latestVersion": curVer,
                "hasUpdate": false,
                "releaseUrl": "https://github.com/\(GITHUB_REPO)/releases"
            ])
            return
        }
        guard res.status >= 200 && res.status < 300,
              let root = (try? JSONSerialization.jsonObject(with: res.data)) as? [String: Any],
              let tagName = root["tag_name"] as? String else {
            sendJSON(fd: fd, status: 200, obj: [
                "supported": true,
                "repo": GITHUB_REPO,
                "currentVersion": curVer,
                "hasUpdate": false,
                "error": "GitHub 返回 HTTP \(res.status)"
            ])
            return
        }
        let latestVer = tagName.replacingOccurrences(of: "^[vV]", with: "", options: .regularExpression)
        let hasUpdate = compareSemver(curVer, latestVer) < 0
        let releaseUrl = (root["html_url"] as? String) ?? "https://github.com/\(GITHUB_REPO)/releases"
        let releaseNotes = (root["body"] as? String) ?? ""
        let publishedAt = (root["published_at"] as? String) ?? ""
        let assets = (root["assets"] as? [[String: Any]]) ?? []
        var dmgUrl = ""
        for a in assets {
            if let name = a["name"] as? String, name.lowercased().hasSuffix(".dmg"),
               let dl = a["browser_download_url"] as? String {
                dmgUrl = dl
                break
            }
        }
        sendJSON(fd: fd, status: 200, obj: [
            "supported": true,
            "repo": GITHUB_REPO,
            "currentVersion": curVer,
            "latestVersion": latestVer,
            "tagName": tagName,
            "hasUpdate": hasUpdate,
            "releaseUrl": releaseUrl,
            "releaseNotes": releaseNotes,
            "publishedAt": publishedAt,
            "dmgUrl": dmgUrl
        ])
    }

    private func runShell(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: args[0])
        p.arguments = Array(args.dropFirst())
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        } catch {
            return -1
        }
    }

    private func handleUpdateInstall(fd: Int32, body: Data) {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let dmgUrlStr = json["dmgUrl"] as? String,
              let dmgURL = URL(string: dmgUrlStr),
              (dmgUrlStr.hasPrefix("https://github.com/\(GITHUB_REPO)/releases/download/") ||
               dmgUrlStr.hasPrefix("https://objects.githubusercontent.com/")) else {
            sendJSON(fd: fd, status: 400, obj: ["ok": false, "error": "无效的更新包地址"])
            return
        }
        let appPath = Bundle.main.bundlePath
        guard appPath.hasSuffix(".app") else {
            sendJSON(fd: fd, status: 400, obj: ["ok": false, "error": "当前不是 .app 包运行环境，请从 Releases 手动下载更新"])
            return
        }
        let parentDir = (appPath as NSString).deletingLastPathComponent
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: parentDir) else {
            sendJSON(fd: fd, status: 403, obj: ["ok": false, "error": "没有目录写入权限（\(parentDir)），请手动从 Releases 下载 .dmg 覆盖安装"])
            return
        }

        var req = URLRequest(url: dmgURL)
        req.setValue("QianwenMultimodalStudio/\(currentAppVersion())", forHTTPHeaderField: "User-Agent")
        let res = syncFetch(req)
        if let err = res.error {
            sendJSON(fd: fd, status: 502, obj: ["ok": false, "error": "下载更新包失败: \(err.localizedDescription)"])
            return
        }
        guard res.status >= 200 && res.status < 300 && res.data.count > 10000 else {
            sendJSON(fd: fd, status: 502, obj: ["ok": false, "error": "更新包下载异常（HTTP \(res.status)）"])
            return
        }

        let uid = UUID().uuidString.prefix(8)
        let dmgPath = "/tmp/hw_update_\(uid).dmg"
        let mountDir = "/tmp/hw_mount_\(uid)"
        let stagedApp = "\(parentDir)/.QianwenMultimodalStudio.app.new.\(uid)"
        let scriptPath = "/tmp/hw_apply_update_\(uid).sh"

        do {
            try res.data.write(to: URL(fileURLWithPath: dmgPath))
            try fm.createDirectory(atPath: mountDir, withIntermediateDirectories: true)
        } catch {
            sendJSON(fd: fd, status: 500, obj: ["ok": false, "error": "写入临时更新包失败: \(error.localizedDescription)"])
            return
        }

        defer {
            _ = runShell(["/usr/bin/hdiutil", "detach", mountDir, "-force"])
            try? fm.removeItem(atPath: mountDir)
            try? fm.removeItem(atPath: dmgPath)
        }

        let attachCode = runShell(["/usr/bin/hdiutil", "attach", dmgPath, "-nobrowse", "-readonly", "-quiet", "-mountpoint", mountDir])
        guard attachCode == 0 else {
            sendJSON(fd: fd, status: 500, obj: ["ok": false, "error": "挂载更新镜像失败"])
            return
        }

        let foundApp: String? = (try? fm.contentsOfDirectory(atPath: mountDir))?
            .first(where: { $0.hasSuffix(".app") })
            .map { "\(mountDir)/\($0)" }
        guard let srcApp = foundApp,
              fm.isExecutableFile(atPath: "\(srcApp)/Contents/MacOS/HappyWanStudio") else {
            sendJSON(fd: fd, status: 500, obj: ["ok": false, "error": "更新镜像中未找到有效的 .app 应用"])
            return
        }

        try? fm.removeItem(atPath: stagedApp)
        let cpCode = runShell(["/usr/bin/ditto", srcApp, stagedApp])
        guard cpCode == 0 else {
            try? fm.removeItem(atPath: stagedApp)
            sendJSON(fd: fd, status: 500, obj: ["ok": false, "error": "解压新版应用失败"])
            return
        }

        let pid = getpid()
        let escApp = appPath.replacingOccurrences(of: "'", with: "'\\''")
        let escStaged = stagedApp.replacingOccurrences(of: "'", with: "'\\''")
        let escBackup = "\(appPath).bak.\(uid)".replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/sh
        PID=\(pid)
        for i in $(seq 1 60); do
          if ! kill -0 "$PID" 2>/dev/null; then break; fi
          sleep 0.2
        done
        mv '\(escApp)' '\(escBackup)' && mv '\(escStaged)' '\(escApp)' && rm -rf '\(escBackup)'
        if [ ! -d '\(escApp)' ] && [ -d '\(escBackup)' ]; then
          mv '\(escBackup)' '\(escApp)'
        fi
        /usr/bin/open '\(escApp)'
        rm -f "$0"
        """
        do {
            try script.write(toFile: scriptPath, atomically: true, encoding: .utf8)
            _ = runShell(["/bin/chmod", "+x", scriptPath])
        } catch {
            try? fm.removeItem(atPath: stagedApp)
            sendJSON(fd: fd, status: 500, obj: ["ok": false, "error": "生成更新脚本失败"])
            return
        }

        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.arguments = ["-c", "nohup '\(scriptPath)' >/dev/null 2>&1 &"]
        try? launcher.run()

        sendJSON(fd: fd, status: 200, obj: ["ok": true, "relaunching": true])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            NSApp.terminate(nil)
        }
    }
}

// MARK: - macOS Native AppKit + WKWebView Shell
final class LoginWebDelegate: NSObject, WKUIDelegate, WKNavigationDelegate {
    weak var webView: WKWebView?
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, WKUIDelegate, WKNavigationDelegate, WKDownloadDelegate {
    var window: NSWindow!
    var webView: WKWebView!
    var server: LocalProxyServer!
    var loginWindow: NSWindow?
    var loginWebView: WKWebView?
    let loginDelegate = LoginWebDelegate()

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let htmlURL = Bundle.main.url(forResource: "index", withExtension: "html"),
              let htmlData = try? Data(contentsOf: htmlURL) else {
            NSApp.terminate(nil)
            return
        }
        let qrData: Data = {
            if let u = Bundle.main.url(forResource: "qrcode.min", withExtension: "js"),
               let d = try? Data(contentsOf: u) { return d }
            return Data()
        }()

        server = LocalProxyServer(indexHTML: htmlData, qrcodeJS: qrData)
        server.onOpenLoginWindow = { [weak self] url in
            DispatchQueue.main.async { self?.showLoginWindow(url: url) }
        }
        server.onCloseLoginWindow = { [weak self] in
            DispatchQueue.main.async { self?.closeLoginWindow() }
        }
        server.onChooseSaveURL = { [weak self] suggestedName in
            let sem = DispatchSemaphore(value: 0)
            var chosen: URL? = nil
            DispatchQueue.main.async {
                let save = NSSavePanel()
                save.nameFieldStringValue = suggestedName
                save.canCreateDirectories = true
                if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
                    save.directoryURL = downloads
                }
                if let win = self?.window {
                    NSApp.activate(ignoringOtherApps: true)
                    save.beginSheetModal(for: win) { resp in
                        if resp == .OK { chosen = save.url }
                        sem.signal()
                    }
                } else {
                    if save.runModal() == .OK { chosen = save.url }
                    sem.signal()
                }
            }
            sem.wait()
            return chosen
        }
        let port = server.start()

        setupMenu()

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")

        let rect = NSRect(x: 0, y: 0, width: 1360, height: 860)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Qianwen Multimodal Studio"
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(red: 0.043, green: 0.043, blue: 0.051, alpha: 1.0)
        window.center()

        webView = WKWebView(frame: rect, configuration: cfg)
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        window.contentView = webView
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if let url = URL(string: "http://127.0.0.1:\(port)/") {
            webView.load(URLRequest(url: url))
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func showLoginWindow(url: URL) {
        if let lw = loginWindow, let lwv = loginWebView {
            lwv.load(URLRequest(url: url))
            lw.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let rect = NSRect(x: 0, y: 0, width: 540, height: 720)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "千问账号登录与授权（支持千问 App / 支付宝 / 淘宝扫码）"
        win.isReleasedWhenClosed = false
        win.center()
        let wv = WKWebView(frame: rect, configuration: cfg)
        loginDelegate.webView = wv
        wv.uiDelegate = loginDelegate
        wv.navigationDelegate = loginDelegate
        win.contentView = wv
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        wv.load(URLRequest(url: url))
        self.loginWindow = win
        self.loginWebView = wv
    }

    func closeLoginWindow() {
        loginWindow?.orderOut(nil)
    }

    @objc func checkUpdatesFromMenu() {
        webView?.evaluateJavaScript("if (typeof openUpdateModal === 'function') openUpdateModal(true);", completionHandler: nil)
    }

    private func setupMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Check for Updates…", action: #selector(checkUpdatesFromMenu), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Quit Qianwen Multimodal Studio", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    // Native <input type="file"> picker
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.beginSheetModal(for: window) { resp in
            completionHandler(resp == .OK ? panel.urls : nil)
        }
    }

    // Open external links in default browser
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    // Handle downloads (both <a download> navigationAction and Content-Disposition navigationResponse)
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences, decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download, preferences)
            return
        }
        decisionHandler(.allow, preferences)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if let http = navigationResponse.response as? HTTPURLResponse {
            let disp = http.allHeaderFields.first { String(describing: $0.key).lowercased() == "content-disposition" }?.value as? String
            if let d = disp, d.lowercased().contains("attachment") {
                decisionHandler(.download)
                return
            }
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let save = NSSavePanel()
        save.nameFieldStringValue = suggestedFilename
        save.beginSheetModal(for: window) { resp in
            completionHandler(resp == .OK ? save.url : nil)
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
