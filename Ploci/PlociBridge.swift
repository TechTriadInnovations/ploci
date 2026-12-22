import AuthenticationServices
import CryptoKit
import StoreKit
import CoreLocation
import Security
import PhotosUI
import AVFoundation
import UniformTypeIdentifiers
import UIKit
import WebKit

final class PlociBridge: NSObject, WKScriptMessageHandler {
    static let handlerName = "plociBridge"
    private let protocolVersion = 1
    private var appleLogin: (requestId: String, nonce: String, controller: ASAuthorizationController)?
    private var inlinePlaces: [String: CLLocationCoordinate2D] = [:]
    private var mediaRequest: String?
    private var purchasing = false
    private var orderUpdates: Task<Void, Never>?
    private var verifiedOrders = [String: StoreKit.Transaction]()
    private weak var webView: WKWebView?
    private weak var presenter: UIViewController?
    private weak var currentToast: UILabel?
    private weak var currentMap: NativeMapViewController?
    private let entryURL: URL

    init(webView: WKWebView, presenter: UIViewController, entryURL: URL) {
        self.webView = webView
        self.presenter = presenter
        self.entryURL = entryURL
        super.init()
        // 延迟批准的订单也走同一套同账号补单流程。
        orderUpdates = Task { @MainActor [weak self] in
            for await update in StoreKit.Transaction.updates {
                guard !Task.isCancelled else { break }
                if case .verified(let order) = update, order.productType == .consumable, order.revocationDate == nil {
                    self?.send(["version": 1, "event": "purchase.updated"])
                }
            }
        }
    }

    deinit { orderUpdates?.cancel() }

    static func isTrusted(_ url: URL, entryURL: URL) -> Bool {
        entryURL.isFileURL && url.isFileURL && url.standardizedFileURL.path == entryURL.standardizedFileURL.path
    }

    static func isWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else { return false }
        return scheme == "http" || scheme == "https"
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.handlerName,
              message.frameInfo.isMainFrame,
              let senderURL = message.frameInfo.request.url,
              Self.isTrusted(senderURL, entryURL: entryURL),
              let body = message.body as? [String: Any],
              let requestId = body["requestId"] as? String, !requestId.isEmpty else { return }

        guard body["version"] as? Int == protocolVersion, let command = body["command"] as? String else {
            reply(requestId, error: "Unsupported bridge request")
            return
        }

        let payload = body["payload"] as? [String: Any] ?? [:]
        switch command {
        case "feedback.selection":
            UISelectionFeedbackGenerator().selectionChanged()
            reply(requestId)
        case "media.pick":
            pickMedia(requestId, payload: payload)
        case "share.copy":
            guard let link = payload["link"] as? String,
                  link.hasPrefix("https://maps.apple.com/?ll=") || link.hasPrefix("ploci://notes/") else {
                return reply(requestId, error: "Invalid link")
            }
            UIPasteboard.general.string = link
            reply(requestId)
        case "auth.apple":
            guard appleLogin == nil, presenter?.view.window != nil else {
                return reply(requestId, error: "Sign in unavailable")
            }
            let request = ASAuthorizationAppleIDProvider().createRequest()
            guard let nonce = payload["nonce"] as? String, !nonce.isEmpty else {
                return reply(requestId, error: "Missing Apple challenge")
            }
            request.nonce = SHA256.hash(data: Data(nonce.utf8)).map { String(format: "%02x", $0) }.joined()
            request.requestedScopes = [.email, .fullName]
            let controller = ASAuthorizationController(authorizationRequests: [request])
            appleLogin = (requestId, nonce, controller)
            controller.delegate = self
            controller.presentationContextProvider = self
            controller.performRequests()

            // 等待时间与服务端挑战有效期一致，过期后释放请求，避免重试被旧弹窗拦住。
            let seconds = min(300, max(1, payload["timeoutSeconds"] as? Int ?? 295))
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self] in
                guard let self, let login = self.appleLogin, login.requestId == requestId else { return }
                self.appleLogin = nil
                if #available(iOS 16.0, *) { login.controller.cancel() }
                self.reply(requestId, error: "apple_timeout")
            }
        case "purchase.start":
            guard entryURL.isFileURL, !purchasing,
                  let productId = payload["productId"] as? String,
                  let userId = UUID(uuidString: payload["userId"] as? String ?? "") else {
                return reply(requestId, error: "Purchase unavailable")
            }
            purchasing = true
            Task { @MainActor in
                defer { purchasing = false }
                do {
                    let result = try await purchase(productId, userId: userId)
                    reply(requestId, data: try paymentPayload(result))
                } catch let error as PurchaseError {
                    reply(requestId, error: error.message)
                } catch {
                    reply(requestId, error: "Purchase not completed. Reopen the Coin Store to check for an unfinished purchase.")
                }
            }
        case "purchase.pending":
            guard entryURL.isFileURL, !purchasing,
                  let userId = UUID(uuidString: payload["userId"] as? String ?? "") else {
                return reply(requestId, error: "Purchase recovery unavailable")
            }
            purchasing = true
            Task { @MainActor in
                defer { purchasing = false }
                do {
                    var orders: [[String: String]] = []
                    for await result in StoreKit.Transaction.unfinished {
                        guard case .verified(let order) = result, order.appAccountToken == userId,
                              order.productType == .consumable, order.revocationDate == nil else { continue }
                        orders.append(try paymentPayload(result))
                    }
                    reply(requestId, data: ["orders": orders])
                } catch let error as PurchaseError {
                    reply(requestId, error: error.message)
                } catch {
                    reply(requestId, error: "Could not check unfinished purchases")
                }
            }
        case "purchase.finish":
            guard let id = payload["transactionId"] as? String, let transaction = verifiedOrders.removeValue(forKey: id) else {
                return reply(requestId, error: "Unknown transaction")
            }
            Task { @MainActor in
                await transaction.finish()
                reply(requestId)
            }
        case "push.state", "push.request":
            AppDelegate.shared.bridge = self
            AppDelegate.shared.state(request: command == "push.request") { [weak self] state in
                self?.reply(requestId, data: state)
            }
        case "push.consume":
            AppDelegate.shared.consume(payload["id"] as? String ?? "")
            reply(requestId)
        case "push.clear":
            AppDelegate.shared.clear()
            reply(requestId)
        case "push.badge":
            UIApplication.shared.applicationIconBadgeNumber = max(0, payload["count"] as? Int ?? 0)
            reply(requestId)
        case "push.settings":
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
            reply(requestId)
        case "session.read", "session.write":
            guard entryURL.isFileURL else {
                reply(requestId, error: "Bundled page required")
                return
            }
            if command == "session.write", payload["value"] as? String == "" {
                inlinePlaces.removeAll()
                (presenter as? ViewController)?.clearCityMap()
            }
            session(command, payload: payload, requestId: requestId)
        case "map.open":
            openMap(payload, requestId: requestId)
        case "map.inline":
            updateInlineMap(payload, requestId: requestId)
        case "map.close":
            closeMap(requestId)
        case "navigation.back":
            back(requestId)
        case "navigation.open", "app.openUrl":
            open(payload["url"] as? String, requestId: requestId)
        case "ui.ready":
            (presenter as? ViewController)?.finishLaunch()
            reply(requestId)
        case "ui.statusBar":
            guard let controller = presenter as? ViewController, let light = payload["light"] as? Bool else {
                reply(requestId, error: "Status bar style unavailable")
                return
            }
            controller.setStatusBarLight(light)
            reply(requestId, data: ["light": light])
        case "ui.toast":
            guard let message = payload["message"] as? String, showToast(message) else {
                reply(requestId, error: "Toast unavailable")
                return
            }
            reply(requestId, data: ["shown": true])
        case "ui.alert":
            showAlert(payload, requestId: requestId)
        case "app.version":
            let info = Bundle.main.infoDictionary ?? [:]
            reply(requestId, data: [
                "version": info["CFBundleShortVersionString"] as? String ?? "",
                "build": info["CFBundleVersion"] as? String ?? "",
            ])
        default:
            reply(requestId, error: "Unsupported command")
        }
    }

    private func coordinate(_ fields: [String: Any]?) -> CLLocationCoordinate2D? {
        guard let lat = fields?["lat"] as? Double, let lng = fields?["lng"] as? Double else { return nil }
        let coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lng)
        return CLLocationCoordinate2DIsValid(coordinate) ? coordinate : nil
    }

    private func updateInlineMap(_ payload: [String: Any], requestId: String) {
        let actions = ["show", "hide", "reset", "zoom-in", "zoom-out", "pan", "gesture"]
        guard let controller = presenter as? ViewController, let action = payload["action"] as? String,
              actions.contains(action) else {
            reply(requestId, error: "Inline map unavailable")
            return
        }
        let x = payload["x"] as? Double ?? 0
        let y = payload["y"] as? Double ?? 0
        let scale = min(2, max(0.5, payload["scale"] as? Double ?? 1))
        let anchor = CGPoint(x: payload["atX"] as? Double ?? 0, y: payload["atY"] as? Double ?? 0)

        if let records = payload["places"] as? [[String: Any]] {
            inlinePlaces.removeAll(keepingCapacity: true)
            for record in records {
                guard let placeId = record["placeId"] as? String, let point = coordinate(record) else { continue }
                inlinePlaces[placeId] = point
            }
        }
        if action == "show", let city = payload["city"] as? String {
            controller.setCity(city, coordinates: Array(inlinePlaces.values))
        }
        controller.updateCityMap(action, x: x, y: y, scale: scale, anchor: anchor)

        // 下一轮主线程再投影，避免使用变更前的地图区域。
        DispatchQueue.main.async { [weak self, weak controller] in
            guard let self else { return }
            var points: [String: [String: CGFloat]] = [:]
            if action != "hide" {
                for (id, point) in inlinePlaces {
                    points[id] = controller?.cityMapPoint(for: point)
                }
            }
            reply(requestId, data: ["points": points])
        }
    }

    private func openMap(_ payload: [String: Any], requestId: String) {
        guard let presenter, presenter.presentedViewController == nil, currentMap == nil else {
            reply(requestId, error: "Map unavailable")
            return
        }

        let centre = coordinate(payload["centre"] as? [String: Any]) ?? NativeMapViewController.defaultCentre
        let placeIds = (payload["placeIds"] as? [String]).map { Set($0) }
        let filter = payload["filter"] as? String
        let records = payload["places"] as? [[String: Any]] ?? []
        let annotations = records.compactMap { fields -> MapPlaceAnnotation? in
            guard let id = fields["placeId"] as? String, let name = fields["name"] as? String,
                  (placeIds?.contains(id) ?? true),
                  filter == nil || filter == "All" || (fields["tag"] as? String) == filter,
                  let coordinate = coordinate(fields) else { return nil }
            return MapPlaceAnnotation(placeId: id, name: name, coordinate: coordinate)
        }

        let map = NativeMapViewController(centre: centre, places: annotations)
        currentMap = map
        map.onFinish = { [weak self, weak map] placeId in
            guard let self, let map, !map.isBeingDismissed else { return }
            map.dismiss(animated: true) {
                self.currentMap = nil
                var event: [String: Any] = ["version": self.protocolVersion, "requestId": requestId, "event": "map.finished"]
                if let placeId { event["placeId"] = placeId }
                self.send(event)
            }
        }
        presenter.present(map, animated: true) { [weak self] in
            self?.reply(requestId, data: ["opened": true])
        }
    }

    private func closeMap(_ requestId: String) {
        guard let map = currentMap, !map.isBeingDismissed else {
            reply(requestId, data: ["closed": false])
            return
        }
        if let alert = map.presentedViewController {
            alert.dismiss(animated: false) { [weak map] in map?.onFinish?(nil) }
        } else {
            map.onFinish?(nil)
        }
        reply(requestId, data: ["closed": true])
    }

    private func back(_ requestId: String) {
        webView?.evaluateJavaScript("window.__PLOCI_NAV_BACK__?.() ?? false") { [weak self] value, error in
            if error != nil {
                self?.reply(requestId, error: "Navigation unavailable")
                return
            }
            self?.reply(requestId, data: ["didGoBack": value as? Bool ?? false])
        }
    }

    private func open(_ rawURL: String?, requestId: String) {
        guard let value = rawURL else {
            reply(requestId, error: "Missing URL")
            return
        }

        let destination = value == "settings" ? URL(string: UIApplication.openSettingsURLString) : URL(string: value)
        guard let url = destination,
              Self.isWebURL(url) || url.absoluteString == UIApplication.openSettingsURLString else {
            reply(requestId, error: "Unsupported URL")
            return
        }

        UIApplication.shared.open(url, options: [:]) { [weak self] opened in
            if opened {
                self?.reply(requestId, data: ["opened": true])
            } else {
                self?.reply(requestId, error: "Couldn’t open URL")
            }
        }
    }

    private func showAlert(_ payload: [String: Any], requestId: String) {
        guard let presenter, presenter.presentedViewController == nil,
              let title = payload["title"] as? String, let message = payload["message"] as? String else {
            reply(requestId, error: "Alert unavailable")
            return
        }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        presenter.present(alert, animated: true) { [weak self] in
            self?.reply(requestId, data: ["shown": true])
        }
    }

    private func showToast(_ message: String) -> Bool {
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let view = presenter?.view else { return false }
        currentToast?.removeFromSuperview()
        let label = UILabel()
        label.text = "  " + String(message.prefix(160)) + "  "
        label.textColor = .white
        label.backgroundColor = UIColor(white: 0.1, alpha: 0.94)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textAlignment = .center
        label.numberOfLines = 3
        label.layer.cornerRadius = 16
        label.clipsToBounds = true
        label.alpha = 0
        label.isAccessibilityElement = false
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        currentToast = label

        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -20),
            label.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.86),
            label.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
        ])
        UIAccessibility.post(notification: .announcement, argument: message)
        UIView.animate(withDuration: 0.2) { label.alpha = 1 }
        UIView.animate(withDuration: 0.2, delay: 2, options: []) {
            label.alpha = 0
        } completion: { _ in
            label.removeFromSuperview()
        }
        return true
    }

    func notify(_ change: String) {
        send(["version": protocolVersion, "event": "push.changed", "change": change])
    }

    private func session(_ command: String, payload: [String: Any], requestId: String) {
        #if targetEnvironment(simulator)
        // 未配置开发团队的模拟器没有钥匙串访问组，仅在模拟器使用沙盒文件。
        guard let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return reply(requestId, error: "Session unavailable")
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("local-session")
            if command == "session.read" {
                let value = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                return reply(requestId, data: ["value": value])
            }
            let value = payload["value"] as? String ?? ""
            try Data(value.utf8).write(to: file, options: [.atomic, .completeFileProtection])
            reply(requestId)
        } catch {
            reply(requestId, error: "Could not save session")
        }
        #else
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Ploci.messaging",
            kSecAttrAccount as String: "refresh"
        ]
        if command == "session.read" {
            query[kSecReturnData as String] = true
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return reply(requestId) }
            guard status == errSecSuccess, let data = result as? Data else {
                return reply(requestId, error: "Session unavailable")
            }
            return reply(requestId, data: ["value": String(decoding: data, as: UTF8.self)])
        }
        guard let value = payload["value"] as? String else { return reply(requestId, error: "Invalid session") }
        var status: OSStatus
        if value.isEmpty {
            status = SecItemDelete(query as CFDictionary)
            if status == errSecItemNotFound { status = errSecSuccess }
        } else {
            let fields: [String: Any] = [
                kSecValueData as String: Data(value.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            status = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
            if status == errSecItemNotFound {
                query.merge(fields) { _, new in new }
                status = SecItemAdd(query as CFDictionary, nil)
            }
        }
        reply(requestId, error: status == errSecSuccess ? nil : "Could not save session")
        #endif
    }

    private func reply(_ requestId: String, data: [String: Any] = [:], error: String? = nil) {
        var response: [String: Any] = ["requestId": requestId, "version": protocolVersion, "ok": error == nil]
        if let error {
            response["error"] = error
        } else {
            response["data"] = data
        }
        send(response)
    }

    private func send(_ response: [String: Any]) {
        guard let url = webView?.url, Self.isTrusted(url, entryURL: entryURL),
              let bytes = try? JSONSerialization.data(withJSONObject: response),
              let json = String(data: bytes, encoding: .utf8) else { return }
        webView?.evaluateJavaScript("window.__PLOCI_BRIDGE_RECEIVE__?.(\(json))", completionHandler: nil)
    }
}

extension PlociBridge: ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        presenter?.view.window ?? ASPresentationAnchor()
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        guard let login = appleLogin, login.controller === controller else { return }
        appleLogin = nil
        guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
              let data = credential.identityToken, let token = String(data: data, encoding: .utf8), !token.isEmpty else {
            return reply(login.requestId, error: "Apple sign in unavailable")
        }
        var result = ["identityToken": token, "nonce": login.nonce]
        if let name = credential.fullName {
            let displayName = PersonNameComponentsFormatter().string(from: name).trimmingCharacters(in: .whitespacesAndNewlines)
            if !displayName.isEmpty { result["displayName"] = displayName }
        }
        reply(login.requestId, data: result)
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        guard let login = appleLogin, login.controller === controller else { return }
        appleLogin = nil
        // 系统中断也可能返回 canceled，不能断言用户主动取消。
        let code = (error as NSError).code
        reply(login.requestId, error: "apple_authorization_\(code)")
    }

    private enum PurchaseError: Error {
        case cancelled, pending, receiptUnavailable

        var message: String {
            switch self {
            case .cancelled: return "Purchase cancelled"
            case .pending: return "Apple is still processing this purchase. Check again in the Coin Store later."
            case .receiptUnavailable: return "Apple receipt unavailable. Reopen the Coin Store to retry."
            }
        }
    }

    private func paymentPayload(_ result: VerificationResult<StoreKit.Transaction>) throws -> [String: String] {
        guard case .verified(let order) = result else { throw StoreKitError.unknown }
        let id = String(order.id)
        var payload = ["transactionId": id, "productId": order.productID]
        let sandbox: Bool
        if #available(iOS 16, *) {
            sandbox = order.environment == .sandbox
        } else {
            sandbox = order.environmentStringRepresentation.caseInsensitiveCompare("Sandbox") == .orderedSame
        }
        if sandbox {
            payload["signedTransaction"] = result.jwsRepresentation
        } else {
            guard let url = Bundle.main.appStoreReceiptURL, let data = try? Data(contentsOf: url), !data.isEmpty else {
                throw PurchaseError.receiptUnavailable
            }
            payload["receiptData"] = data.base64EncodedString()
        }
        verifiedOrders[id] = order
        return payload
    }

    private func purchase(_ id: String, userId: UUID) async throws -> VerificationResult<StoreKit.Transaction> {
        // 同账号、同商品先补交旧单，后台确认入账后再结束交易。
        for await result in StoreKit.Transaction.unfinished {
            if case .verified(let order) = result, order.productID == id, order.appAccountToken == userId,
               order.productType == .consumable, order.revocationDate == nil {
                return result
            }
        }
        guard let product = try await Product.products(for: [id]).first, product.type == .consumable else {
            throw StoreKitError.unknown
        }
        switch try await product.purchase(options: [.appAccountToken(userId)]) {
        case .success(let result):
            guard case .verified(let order) = result, order.appAccountToken == userId else { throw StoreKitError.unknown }
            return result
        case .pending: throw PurchaseError.pending
        case .userCancelled: throw PurchaseError.cancelled
        @unknown default: throw StoreKitError.unknown
        }
    }
}

extension PlociBridge: PHPickerViewControllerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    private func pickMedia(_ requestId: String, payload: [String: Any]) {
        guard mediaRequest == nil, let presenter, presenter.presentedViewController == nil,
              presenter.view.window != nil else {
            return reply(requestId, error: "Photo picker unavailable.")
        }
        mediaRequest = requestId
        if payload["source"] as? String == "camera" {
            guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
                return finishMedia(error: "Camera unavailable on this device.")
            }
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.mediaRequest == requestId else { return }
                    guard granted else { return self.finishMedia(error: "Allow camera access in Settings.") }
                    guard presenter.presentedViewController == nil, presenter.view.window != nil else {
                        return self.finishMedia()
                    }
                    let camera = UIImagePickerController()
                    camera.sourceType = .camera
                    camera.delegate = self
                    camera.modalPresentationStyle = .fullScreen
                    presenter.present(camera, animated: true)
                }
            }
            return
        }
        var config = PHPickerConfiguration()
        config.filter = payload["video"] as? Bool == true ? .any(of: [.images, .videos]) : .images
        config.selectionLimit = min(7, max(1, payload["limit"] as? Int ?? 1))
        config.selection = .ordered
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        presenter.present(picker, animated: true)
    }

    private func finishMedia(_ files: [String] = [], error: String? = nil) {
        guard let id = mediaRequest else { return }
        mediaRequest = nil
        reply(id, data: ["files": files], error: error)
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
        finishMedia()
    }

    func imagePickerController(_ picker: UIImagePickerController,
                               didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true)
        guard let image = info[.originalImage] as? UIImage else {
            return finishMedia(error: "Could not read photo.")
        }
        encodePhoto(image, remaining: [], files: [])
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        readSelection(results.map(\.itemProvider), files: [])
    }

    // 依次读取，避免多张原图同时解码，并保留相册选择顺序。
    private func readSelection(_ providers: [NSItemProvider], files: [String]) {
        // 在跨桥传输前拦截超过笔记总大小限制的多选内容。
        let encodedSize = files.reduce(0) { $0 + $1.utf8.count }
        guard encodedSize <= 3_334_000 else { return finishMedia(error: "Choose smaller photos or videos.") }
        guard let provider = providers.first else { return finishMedia(files) }
        let remaining = Array(providers.dropFirst())
        if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
            provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, _ in
                var video: String?
                if let url, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                   size <= 2_500_000, let data = try? Data(contentsOf: url) {
                    let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "video/quicktime"
                    video = "data:\(mime);base64," + data.base64EncodedString()
                }
                DispatchQueue.main.async {
                    guard let video else { return self.finishMedia(error: "Choose a smaller video.") }
                    self.readSelection(remaining, files: files + [video])
                }
            }
            return
        }
        provider.loadObject(ofClass: UIImage.self) { object, _ in
            guard let image = object as? UIImage else {
                DispatchQueue.main.async { self.finishMedia(error: "Could not read photo.") }
                return
            }
            self.encodePhoto(image, remaining: remaining, files: files)
        }
    }

    private func encodePhoto(_ image: UIImage, remaining: [NSItemProvider], files: [String]) {
        DispatchQueue.global(qos: .userInitiated).async {
            let scale = min(1, 1600 / max(image.size.width, image.size.height, 1))
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let photo = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
            let budget = min(990_000, 2_500_000 / (remaining.count + files.count + 1))
            var encoded: String?
            for quality in [0.85, 0.65, 0.45, 0.3] as [CGFloat] {
                if let data = photo.jpegData(compressionQuality: quality), data.count <= budget {
                    encoded = "data:image/jpeg;base64," + data.base64EncodedString()
                    break
                }
            }
            DispatchQueue.main.async {
                guard let encoded else { return self.finishMedia(error: "Choose smaller photos.") }
                self.readSelection(remaining, files: files + [encoded])
            }
        }
    }
}
