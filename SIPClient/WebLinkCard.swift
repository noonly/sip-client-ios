import AVFoundation
import CryptoKit
import ImageIO
import SwiftUI
import UIKit

struct WebLinkCard: View {
    let url: URL
    let message: String
    @State private var metadata: WebLinkMetadata?

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func firstURL(in text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.contains(where: \.isWhitespace), let url = ShareInbox.webURL(trimmed) { return url }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return detector?.matches(in: text, range: range).lazy.compactMap {
            $0.url.flatMap { ShareInbox.webURL($0.absoluteString) }
        }.first
    }

    var body: some View {
        let preview = metadata ?? WebLinkMetadata.cached(for: url)
        let isVideo = preview?.isVideo == true || WebLinkMetadata.isVideoLink(url)
        VStack(alignment: .leading, spacing: 4) {
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if ShareInbox.webURL(trimmed)?.absoluteString != url.absoluteString {
                Text(message)
                    .padding(.horizontal, 10)
                    .padding(.top, 7)
            }
            Link(destination: url) {
                VStack(alignment: .leading, spacing: 0) {
                    if let image = preview?.image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 242, height: 132)
                            .clipped()
                            .overlay {
                                if isVideo {
                                    Image(systemName: "play.fill")
                                        .foregroundStyle(.white)
                                        .frame(width: 38, height: 38)
                                        .background(.black.opacity(0.7), in: .circle)
                                }
                            }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Label(preview?.title ?? url.host ?? url.absoluteString,
                              systemImage: isVideo ? "play.rectangle" : "link")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        if let description = preview?.description {
                            Text(description).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
                        }
                        Text(url.host ?? url.absoluteString)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(width: 242, alignment: .leading)
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(.rect(cornerRadius: 12))
        .task(id: url) {
            let preview = await WebLinkMetadata.preview(for: url)
            if !Task.isCancelled { metadata = preview }
        }
    }
}

@MainActor
private final class WebLinkMetadata {
    let title: String?
    let description: String?
    let image: UIImage?
    let isVideo: Bool
    private let expiresAt: Date?

    private struct Stored: Codable {
        let title: String?
        let description: String?
        let thumbnail: Data?
        let isVideo: Bool
        let expiresAt: Date?
    }

    private static let directory = URL.cachesDirectory.appendingPathComponent("WebLinkPreviews", isDirectory: true)
    private static var inFlight: [URL: Task<WebLinkMetadata, Never>] = [:]

    private static let cache: NSCache<NSURL, WebLinkMetadata> = {
        let cache = NSCache<NSURL, WebLinkMetadata>()
        cache.countLimit = 80
        cache.totalCostLimit = 20 * 1024 * 1024
        return cache
    }()

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        return URLSession(configuration: config, delegate: WebPreviewRedirects(), delegateQueue: nil)
    }()

    private init(title: String?, description: String? = nil, image: UIImage?, isVideo: Bool,
                 expiresAt: Date? = nil) {
        self.title = title
        self.description = description
        self.image = image
        self.isVideo = isVideo
        self.expiresAt = expiresAt
    }

    private var isCurrent: Bool { expiresAt.map { $0 > .now } ?? true }

    nonisolated static func isDirectVideo(_ url: URL) -> Bool {
        ["mp4", "m4v", "mov", "m3u8"].contains(url.pathExtension.lowercased())
    }

    static func isVideoLink(_ url: URL) -> Bool {
        isDirectVideo(url) || youtubeVideoID(url) != nil || isDouyinVideo(url)
    }

    private static func youtubeVideoID(_ url: URL) -> String? {
        let path = url.path.split(separator: "/")
        let id: String?
        switch url.host?.lowercased() {
        case "youtu.be", "www.youtu.be":
            id = path.count == 1 ? path.first.map(String.init) : nil
        case "youtube.com", "www.youtube.com", "m.youtube.com":
            if url.path == "/watch" {
                id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "v" })?.value
            } else if path.count == 2, ["shorts", "live", "embed"].contains(path[0]) {
                id = String(path[1])
            } else {
                id = nil
            }
        default:
            id = nil
        }
        guard let id, id.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil,
              id.utf8.count == 11 else { return nil }
        return id
    }

    private static func isDouyinVideo(_ url: URL) -> Bool {
        switch url.host?.lowercased() {
        case "v.douyin.com": return !url.path.split(separator: "/").isEmpty
        case "douyin.com", "www.douyin.com", "m.douyin.com", "www.iesdouyin.com":
            return url.path.hasPrefix("/video/") || url.path.hasPrefix("/share/video/")
        default: return false
        }
    }

    static func cached(for url: URL) -> WebLinkMetadata? {
        guard WebPreviewRedirects.allows(url) else { return nil }
        let key = url as NSURL
        if let metadata = cache.object(forKey: key), metadata.isCurrent { return metadata }
        guard let data = try? Data(contentsOf: cacheFile(for: url)),
              let entry = try? JSONDecoder().decode(Stored.self, from: data) else { return nil }
        let metadata = WebLinkMetadata(title: entry.title, description: entry.description,
                                       image: entry.thumbnail.flatMap { UIImage(data: $0) },
                                       isVideo: entry.isVideo, expiresAt: entry.expiresAt)
        guard metadata.isCurrent else { return nil }
        remember(metadata, for: url)
        return metadata
    }

    static func preview(for url: URL) async -> WebLinkMetadata? {
        guard WebPreviewRedirects.allows(url) else { return nil }
        if let cached = cached(for: url) { return cached }
        if let pending = inFlight[url] { return await pending.value }
        let task = Task {
            let metadata = await fetchPreview(for: url) ?? .init(
                title: nil, image: nil, isVideo: isVideoLink(url), expiresAt: .now.addingTimeInterval(3600)
            )
            remember(metadata, for: url)
            save(metadata, for: url)
            inFlight[url] = nil
            return metadata
        }
        inFlight[url] = task
        return await task.value
    }

    private static func cacheFile(for url: URL) -> URL {
        let key = youtubeVideoID(url) != nil || isDouyinVideo(url) ? "video-preview-v2:" + url.absoluteString : url.absoluteString
        let digest = SHA256.hash(data: Data(key.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name).appendingPathExtension("json")
    }

    private static func remember(_ metadata: WebLinkMetadata, for url: URL) {
        let frame = metadata.image?.cgImage
        cache.setObject(metadata, forKey: url as NSURL, cost: (frame?.bytesPerRow ?? 0) * (frame?.height ?? 0))
    }

    private static func save(_ metadata: WebLinkMetadata, for url: URL) {
        let stored = Stored(title: metadata.title, description: metadata.description,
                            thumbnail: metadata.image?.jpegData(compressionQuality: 0.8),
                            isVideo: metadata.isVideo, expiresAt: metadata.expiresAt)
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(stored).write(to: cacheFile(for: url), options: [.atomic, .completeFileProtection])
            let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
            guard files.count > 200 else { return }
            let oldest = files.map { file in
                (file, (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            }.sorted { $0.1 < $1.1 }
            for (file, _) in oldest.prefix(files.count - 200) { try? manager.removeItem(at: file) }
        } catch {
            // The in-memory cache remains available if the cache directory is unavailable.
        }
    }

    private static func fetchPreview(for url: URL) async -> WebLinkMetadata? {
        let metadata: WebLinkMetadata
        if isDirectVideo(url) {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 484, height: 300)
            let image = try? await generator.image(at: .zero).image
            metadata = .init(title: url.lastPathComponent, image: image.map { UIImage(cgImage: $0) }, isVideo: true)
        } else {
            let page = try? await fetch(url, limit: 256 * 1024, mimePrefix: "text/html")
            guard !Task.isCancelled else { return nil }
            let pageURL = page?.1 ?? url
            let tags = page.map { PageMetadata(html: String(decoding: $0.0, as: UTF8.self)) }
            let values = tags?.values ?? [:]
            let poster = values["og:image:secure_url"] ?? values["og:image"]
                ?? values["twitter:image"] ?? values["twitter:image:src"] ?? values["thumbnailurl"]
            let videoID = youtubeVideoID(pageURL) ?? youtubeVideoID(url)
            let youtubePoster = videoID.flatMap { URL(string: "https://i.ytimg.com/vi/\($0)/hqdefault.jpg") }
            let pagePoster = poster.flatMap { URL(string: $0, relativeTo: pageURL)?.absoluteURL }
            var image = await thumbnail(from: youtubePoster ?? pagePoster)
            if image == nil, youtubePoster != nil { image = await thumbnail(from: pagePoster) }
            guard page != nil || image != nil else { return nil }
            let isVideo = isVideoLink(url) || isVideoLink(pageURL)
                || values["og:type"]?.hasPrefix("video") == true
                || values["og:video"] != nil || values["twitter:player"] != nil
            metadata = .init(title: values["og:title"] ?? values["twitter:title"] ?? tags?.title,
                             description: values["og:description"] ?? values["description"]
                                ?? values["twitter:description"],
                             image: image, isVideo: isVideo,
                             expiresAt: isVideo && image == nil ? .now.addingTimeInterval(3600) : nil)
        }
        return metadata
    }

    private static func thumbnail(from url: URL?) async -> UIImage? {
        guard let url, let (bytes, _) = try? await fetch(url, limit: 1024 * 1024, mimePrefix: "image/") else {
            return nil
        }
        let frame = await Task.detached(priority: .utility) {
            let settings = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 484
            ] as CFDictionary
            return CGImageSourceCreateWithData(bytes as CFData, nil).flatMap {
                CGImageSourceCreateThumbnailAtIndex($0, 0, settings)
            }
        }.value
        return frame.map { UIImage(cgImage: $0) }
    }

    private static func fetch(_ url: URL, limit: Int, mimePrefix: String) async throws -> (Data, URL) {
        guard WebPreviewRedirects.allows(url) else { throw URLError(.unsupportedURL) }
        let (bytes, response) = try await session.bytes(from: url)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let location = http.url, http.mimeType?.hasPrefix(mimePrefix) == true else {
            throw URLError(.badServerResponse)
        }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count == limit { break }
        }
        return (data, location)
    }
}

private final class WebPreviewRedirects: NSObject, URLSessionTaskDelegate {
    static func allows(_ url: URL) -> Bool {
        guard let validated = ShareInbox.webURL(url.absoluteString), validated.scheme?.lowercased() == "https",
              validated.port == nil || validated.port == 443,
              let host = validated.host?.lowercased(),
              let suffix = host.split(separator: ".").last,
              host.contains("."), !host.hasSuffix("."), !["localhost", "local", "internal", "test", "lan"].contains(suffix),
              suffix.contains(where: \.isLetter) else { return false }
        return true
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(Self.allows) == true ? request : nil)
    }
}

private struct PageMetadata {
    private static let meta = try? NSRegularExpression(pattern: #"<meta\b[^>]*>"#, options: .caseInsensitive)
    private static let attribute = try? NSRegularExpression(pattern: #"([\w:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)
    private static let titleTag = try? NSRegularExpression(pattern: #"<title\b[^>]*>(.*?)</title\s*>"#,
                                                          options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static let entity = try? NSRegularExpression(pattern: #"&(#(?:x[0-9a-f]+|[0-9]+)|amp|quot|apos|lt|gt|nbsp);"#,
                                                        options: .caseInsensitive)
    var values: [String: String] = [:]
    let title: String?

    init(html: String) {
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        for match in Self.meta?.matches(in: html, range: range) ?? [] {
            guard let tagRange = Range(match.range, in: html) else { continue }
            let tag = String(html[tagRange])
            let tagBounds = NSRange(tag.startIndex..<tag.endIndex, in: tag)
            var attributes: [String: String] = [:]
            for attribute in Self.attribute?.matches(in: tag, range: tagBounds) ?? [] {
                guard let name = Range(attribute.range(at: 1), in: tag),
                      let value = (2...4).compactMap({ Range(attribute.range(at: $0), in: tag) }).first else { continue }
                attributes[tag[name].lowercased()] = Self.clean(String(tag[value]))
            }
            if let name = (attributes["property"] ?? attributes["name"] ?? attributes["itemprop"])?.lowercased(),
               let content = attributes["content"], !content.isEmpty, values[name] == nil {
                values[name] = content
            }
        }
        if let match = Self.titleTag?.firstMatch(in: html, range: range),
           let titleRange = Range(match.range(at: 1), in: html) {
            title = Self.clean(String(html[titleRange]))
        } else {
            title = nil
        }
    }

    private static func clean(_ text: String) -> String {
        let value = NSMutableString(string: text)
        let matches = entity?.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)) ?? []
        let named = ["amp": "&", "quot": "\"","apos": "'", "lt": "<", "gt": ">", "nbsp": " "]
        for match in matches.reversed() {
            guard let range = Range(match.range(at: 1), in: text) else { continue }
            let entity = text[range].lowercased()
            let replacement: String?
            if entity.hasPrefix("#") {
                let hex = entity.hasPrefix("#x")
                replacement = UInt32(entity.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10)
                    .flatMap(UnicodeScalar.init).map(String.init)
            } else {
                replacement = named[entity]
            }
            if let replacement { value.replaceCharacters(in: match.range, with: replacement) }
        }
        return (value as String).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
