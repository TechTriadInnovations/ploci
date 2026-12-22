import CryptoKit
import Foundation
import ZIPFoundation

enum WebResources {
    private static let queue = DispatchQueue(label: "Ploci.webResources", qos: .userInitiated)

    static func prepare(completion: @escaping (Result<URL, Error>) -> Void) {
        queue.async {
            let result = Result { try prepareEntry() }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private static func prepareEntry() throws -> URL {
        guard let archive = Bundle.main.url(forResource: "PlociWeb", withExtension: "zip") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let files = FileManager.default
        let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var root = support.appendingPathComponent("WebResources", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)

        // 同一个版本号也可能重新打包，用压缩包内容区分缓存。
        let data = try Data(contentsOf: archive, options: .mappedIfSafe)
        let version = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let directory = root.appendingPathComponent(version, isDirectory: true)
        let entry = directory.appendingPathComponent("PlociWeb/index.html")
        if files.isReadableFile(atPath: entry.path),
           files.fileExists(atPath: directory.appendingPathComponent("PlociWeb/assets").path) {
            return entry
        }

        // 解压和校验完成后再切换目录，避免中断时留下半份资源。
        let staging = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: staging) }
        try files.unzipItem(at: archive, to: staging)
        guard files.isReadableFile(atPath: staging.appendingPathComponent("PlociWeb/index.html").path),
              files.fileExists(atPath: staging.appendingPathComponent("PlociWeb/assets").path) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if files.fileExists(atPath: directory.path) { try files.removeItem(at: directory) }
        try files.moveItem(at: staging, to: directory)
        let oldVersions = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        for old in oldVersions ?? [] where old.lastPathComponent != version {
            try? files.removeItem(at: old)
        }
        return entry
    }
}
