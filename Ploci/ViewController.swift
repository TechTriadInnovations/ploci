import MapKit
import UIKit
import WebKit

private final class PlociWebView: WKWebView {
    override var inputAccessoryView: UIView? { nil }
}

final class ViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {
    private var entryURL: URL?
    private var webView: WKWebView!
    private var webViewBottom: NSLayoutConstraint!
    private weak var launchArtwork: UIImageView?
    private var cityMap: MKMapView?

    private var statusBarStyle: UIStatusBarStyle = .darkContent

    override var preferredStatusBarStyle: UIStatusBarStyle { statusBarStyle }

    func setStatusBarLight(_ light: Bool) {
        statusBarStyle = light ? .lightContent : .darkContent
        setNeedsStatusBarAppearanceUpdate()
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        let background = UIColor(red: 250 / 255, green: 247 / 255, blue: 248 / 255, alpha: 1)
        view.backgroundColor = background
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        webView = PlociWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.bounces = false
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        webView.scrollView.minimumZoomScale = 1
        webView.scrollView.maximumZoomScale = 1
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)

        webViewBottom = webView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webViewBottom,
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        NotificationCenter.default.addObserver(self, selector: #selector(keyboardFrameChanged(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        // 沿用系统启动图，等首个路由完成渲染后移除。
        let artwork = UIImageView(image: UIImage(named: "LaunchArtwork"))
        artwork.frame = view.bounds
        artwork.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        artwork.contentMode = .scaleAspectFill
        artwork.clipsToBounds = true
        artwork.isUserInteractionEnabled = true
        view.addSubview(artwork)
        launchArtwork = artwork
        loadEntry()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let artwork = self?.launchArtwork else { return }
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.center = CGPoint(x: artwork.bounds.midX, y: artwork.bounds.height * 0.68)
            artwork.addSubview(spinner)
            spinner.startAnimating()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            self?.finishLaunch()
        }
    }

    func finishLaunch() {
        launchArtwork?.removeFromSuperview()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: PlociBridge.handlerName)
    }

    private var currentCity = ""
    private var cityBounds = MKMapRect.null

    func clearCityMap() {
        cityMap?.removeFromSuperview()
        cityMap = nil
        currentCity = ""
        cityBounds = .null
    }

    func setCity(_ city: String, coordinates: [CLLocationCoordinate2D]) {
        guard !coordinates.isEmpty else { return }
        var bounds = MKMapRect.null
        for coordinate in coordinates {
            let point = MKMapPoint(coordinate)
            bounds = bounds.union(MKMapRect(x: point.x, y: point.y, width: 1, height: 1))
        }
        cityBounds = bounds
        if currentCity != city, let map = cityMap { resetCityMap(map) }
        currentCity = city
    }

    func updateCityMap(_ action: String, x: Double, y: Double, scale: Double, anchor: CGPoint) {
        if action == "hide" {
            cityMap?.isHidden = true
            return
        }

        if cityMap == nil {
            let map = MKMapView()
            map.translatesAutoresizingMaskIntoConstraints = false
            map.mapType = .mutedStandard
            map.pointOfInterestFilter = .excludingAll
            map.showsCompass = false
            map.isUserInteractionEnabled = false
            map.accessibilityElementsHidden = true
            map.layoutMargins = UIEdgeInsets(top: 0, left: 0, bottom: 44, right: 0)
            view.insertSubview(map, belowSubview: webView)
            NSLayoutConstraint.activate([
                map.topAnchor.constraint(equalTo: webView.topAnchor),
                map.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
                map.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
                map.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            ])
            view.layoutIfNeeded()
            cityMap = map
            resetCityMap(map)
        }
        guard let map = cityMap else { return }

        map.isHidden = false
        switch action {
        case "reset":
            resetCityMap(map)
        case "zoom-in", "zoom-out":
            let current = map.region
            let scale = action == "zoom-in" ? 0.77 : 1.30
            let latitude = min(120.0, max(0.003, current.span.latitudeDelta * scale))
            guard current.span.latitudeDelta > 0 else { return }
            let longitude = current.span.longitudeDelta * latitude / current.span.latitudeDelta
            let span = MKCoordinateSpan(latitudeDelta: latitude, longitudeDelta: longitude)
            map.setRegion(MKCoordinateRegion(center: current.center, span: span), animated: false)
        case "pan", "gesture":
            let focus = map.convert(anchor, toCoordinateFrom: map)
            let current = map.region
            if abs(scale - 1) > 0.001, current.span.latitudeDelta > 0 {
                let latitude = min(120.0, max(0.003, current.span.latitudeDelta / scale))
                let longitude = current.span.longitudeDelta * latitude / current.span.latitudeDelta
                let span = MKCoordinateSpan(latitudeDelta: latitude, longitudeDelta: longitude)
                map.setRegion(MKCoordinateRegion(center: current.center, span: span), animated: false)
            }
            let projected = map.convert(focus, toPointTo: map)
            // 安全区和底部边距会改变地图中心的屏幕位置，按实际投影计算，避免逐帧漂移。
            let mapCenter = map.convert(map.centerCoordinate, toPointTo: map)
            let center = CGPoint(x: mapCenter.x + projected.x - anchor.x - x,
                                 y: mapCenter.y + projected.y - anchor.y - y)
            map.setCenter(map.convert(center, toCoordinateFrom: map), animated: false)
        default:
            break
        }
    }

    func cityMapPoint(for coordinate: CLLocationCoordinate2D) -> [String: CGFloat]? {
        guard let map = cityMap, !map.isHidden, map.bounds.width > 0, map.bounds.height > 0 else { return nil }
        let point = map.convert(coordinate, toPointTo: map)
        return ["x": point.x / map.bounds.width, "y": point.y / map.bounds.height]
    }

    private func resetCityMap(_ map: MKMapView) {
        guard !cityBounds.isNull else { return }
        let padding = MKMapPointsPerMeterAtLatitude(MKMapPoint(x: cityBounds.midX, y: cityBounds.midY).coordinate.latitude) * 240
        map.setVisibleMapRect(cityBounds.insetBy(dx: -padding, dy: -padding),
                              edgePadding: UIEdgeInsets(top: 120, left: 45, bottom: 250, right: 45), animated: false)
    }

    @objc private func keyboardFrameChanged(_ notification: Notification) {
        guard let window = view.window,
              let info = notification.userInfo,
              let frame = info[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }

        // 缩小 WebView 本身，让 H5 视口跟随键盘，而不是由系统把整页向上推。
        let keyboard = view.convert(frame, from: window.screen.coordinateSpace)
        let overlap = view.bounds.intersection(keyboard)
        let inset = !overlap.isNull && overlap.maxY >= view.bounds.maxY ? overlap.height : 0
        guard webViewBottom.constant != -inset else { return }
        webViewBottom.constant = -inset

        let duration = info[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0
        let curve = info[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 0
        UIView.animate(withDuration: duration, delay: 0,
            options: [.beginFromCurrentState, UIView.AnimationOptions(rawValue: curve << 16)]) {
            self.view.layoutIfNeeded()
        }
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        guard frame.isMainFrame, let url = webView.url, let entryURL,
              PlociBridge.isTrusted(url, entryURL: entryURL) else {
            decisionHandler(.deny)
            return
        }
        // 只允许可信主页面申请媒体权限，系统仍会询问相机和麦克风授权。
        decisionHandler(.grant)
    }

    private func loadEntry() {
        WebResources.prepare { [weak self] result in
            guard let self else { return }
            guard case .success(let url) = result else {
                self.showLoadFailure()
                return
            }
            if self.entryURL == nil {
                self.entryURL = url
                let bridge = PlociBridge(webView: self.webView, presenter: self, entryURL: url)
                self.webView.configuration.userContentController.add(bridge, name: PlociBridge.handlerName)
            }
            self.webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = action.request.url else {
            decisionHandler(.cancel)
            return
        }

        if action.targetFrame?.isMainFrame == true, let entryURL, PlociBridge.isTrusted(url, entryURL: entryURL) {
            decisionHandler(.allow)
            return
        }

        decisionHandler(.cancel)
        if action.navigationType == .linkActivated, PlociBridge.isWebURL(url) {
            UIApplication.shared.open(url)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let failure = error as NSError
        guard !(failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled),
              presentedViewController == nil else { return }
        showLoadFailure()
    }

    private func showLoadFailure() {
        finishLaunch()
        let alert = UIAlertController(title: "Couldn’t load Ploci", message: "Please try again. If this continues, update the app.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Retry", style: .default) { [weak self] _ in self?.loadEntry() })
        present(alert, animated: true)
    }
}
