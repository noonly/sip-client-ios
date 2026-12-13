import AVFoundation
import CryptoKit
import ImageIO
import SwiftUI
import UIKit

struct WebLinkCard: View {
    let url: URL
    let accountKey: String?
    let message: String
    @State private var metadata: WebLinkMetadata?

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func cancelPendingPreviews(accountKey: String) {
        WebLinkMetadata.cancel(accountKey: accountKey)
    }

    static func firstURL(in text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.contains(where: \.isWhitespace), let url = ShareInbox.webURL(trimmed) { return url }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return detector?.matches(in: text, range: range).lazy.compactMap {
            $0.url.flatMap { ShareInbox.webURL($0.absoluteString) }
        }.first
    }

    var body: some View {
        let preview = metadata ?? WebLinkMetadata.cached(for: url, accountKey: accountKey)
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
                        if let byline = preview?.details?.byline {
                            Text(byline).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Text(preview?.details?.site ?? url.host ?? url.absoluteString)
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
            let preview = await WebLinkMetadata.preview(for: url, accountKey: accountKey)
            if !Task.isCancelled { metadata = preview }
        }
    }
}

struct WebLinkSummary: View {
    let url: URL
    let accountKey: String?
    @State private var resolvedURL: URL?
    @State private var resolvedTitle: String?

    var body: some View {
        let title = resolvedURL == url ? resolvedTitle : WebLinkMetadata.cached(for: url, accountKey: accountKey)?.title
        Text("[\(AppLanguage.text("链接"))] " + (title ?? url.host ?? url.absoluteString))
            .task(id: url) {
                let preview = await WebLinkMetadata.preview(for: url, accountKey: accountKey)
                guard !Task.isCancelled else { return }
                resolvedTitle = preview?.title
                resolvedURL = url
            }
    }
}

@MainActor
private final class WebLinkMetadata {
    let title: String?
    let description: String?
    let image: UIImage?
    let isVideo: Bool
    let details: LinkDetails?
    private let expiresAt: Date?

    private struct Stored: Codable {
        let title: String?
        let description: String?
        let details: LinkDetails?
        let thumbnail: Data?
        let isVideo: Bool
        let expiresAt: Date?
    }

    private static var inFlight: [String: Task<WebLinkMetadata, Never>] = [:]

    private static let cache: NSCache<NSString, WebLinkMetadata> = {
        let cache = NSCache<NSString, WebLinkMetadata>()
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
                 details: LinkDetails? = nil, expiresAt: Date? = nil) {
        self.title = title
        self.description = description
        self.image = image
        self.details = details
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

    static func cancel(accountKey: String) {
        let prefix = accountKey + "\n"
        for key in inFlight.keys.filter({ $0.hasPrefix(prefix) }) {
            inFlight.removeValue(forKey: key)?.cancel()
        }
    }

    static func cached(for url: URL, accountKey: String?) -> WebLinkMetadata? {
        guard let accountKey, WebPreviewRedirects.allows(url) else { return nil }
        let key = memoryKey(for: url, accountKey: accountKey) as NSString
        if let metadata = cache.object(forKey: key), metadata.isCurrent { return metadata }
        guard let data = try? Data(contentsOf: cacheFile(for: url, accountKey: accountKey)),
              let entry = try? JSONDecoder().decode(Stored.self, from: data) else { return nil }
        let metadata = WebLinkMetadata(title: entry.title, description: entry.description,
                                       image: entry.thumbnail.flatMap { UIImage(data: $0) },
                                       isVideo: entry.isVideo, details: entry.details, expiresAt: entry.expiresAt)
        guard metadata.isCurrent else { return nil }
        remember(metadata, for: url, accountKey: accountKey)
        return metadata
    }

    static func preview(for url: URL, accountKey: String?) async -> WebLinkMetadata? {
        guard let accountKey, WebPreviewRedirects.allows(url) else { return nil }
        if let cached = cached(for: url, accountKey: accountKey) { return cached }
        let key = memoryKey(for: url, accountKey: accountKey)
        if let pending = inFlight[key] { return await pending.value }
        let task = Task {
            let metadata = await fetchPreview(for: url) ?? .init(
                title: nil, image: nil, isVideo: isVideoLink(url), expiresAt: .now.addingTimeInterval(3600)
            )
            guard !Task.isCancelled else { return metadata }
            remember(metadata, for: url, accountKey: accountKey)
            save(metadata, for: url, accountKey: accountKey)
            inFlight[key] = nil
            return metadata
        }
        inFlight[key] = task
        return await task.value
    }

    private static func memoryKey(for url: URL, accountKey: String) -> String {
        accountKey + "\n" + url.absoluteString
    }

    private static func cacheFile(for url: URL, accountKey: String) throws -> URL {
        let directory = try ShareInbox.accountDirectory(accountKey).appendingPathComponent("WebLinkPreviews", isDirectory: true)
        let key = "rich-link-v3:" + url.absoluteString
        let digest = SHA256.hash(data: Data(key.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name).appendingPathExtension("json")
    }

    private static func remember(_ metadata: WebLinkMetadata, for url: URL, accountKey: String) {
        let frame = metadata.image?.cgImage
        cache.setObject(metadata, forKey: memoryKey(for: url, accountKey: accountKey) as NSString, cost: (frame?.bytesPerRow ?? 0) * (frame?.height ?? 0))
    }

    private static func save(_ metadata: WebLinkMetadata, for url: URL, accountKey: String) {
        let stored = Stored(title: metadata.title, description: metadata.description,
                            details: metadata.details, thumbnail: metadata.image?.jpegData(compressionQuality: 0.8),
                            isVideo: metadata.isVideo, expiresAt: metadata.expiresAt)
        let manager = FileManager.default
        do {
            let file = try cacheFile(for: url, accountKey: accountKey)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(stored).write(to: file, options: [.atomic, .completeFileProtection])
            let files = try manager.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: [.contentModificationDateKey])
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
            let tags: PageMetadata?
            if let data = page?.0 {
                tags = await Task.detached(priority: .utility) {
                    PageMetadata(html: String(decoding: data, as: UTF8.self))
                }.value
            } else {
                tags = nil
            }
            let values = tags?.values ?? [:]
            let videoID = youtubeVideoID(pageURL) ?? youtubeVideoID(url)
            let youtubePoster = videoID.map { "https://i.ytimg.com/vi/\($0)/hqdefault.jpg" }
            let isVideo = isVideoLink(url) || isVideoLink(pageURL)
                || values["og:type"]?.hasPrefix("video") == true
                || values["og:video"] != nil || values["twitter:player"] != nil
            let schema = tags?.structured(preferVideo: isVideo)
            let pageTitle = values["og:title"] ?? values["twitter:title"] ?? schema?.title
            let pagePoster = values["og:image:secure_url"] ?? values["og:image"] ?? values["twitter:image"]
            let alternatePoster = values["twitter:image:src"] ?? values["thumbnailurl"] ?? schema?.poster
            let site = values["og:site_name"] ?? schema?.site
            let author = schema?.author ?? values["author"]
            let embed: EmbedMetadata?
            if (pageTitle == nil || (isVideo && author == nil) || (pagePoster == nil && alternatePoster == nil)),
               let endpoint = embedEndpoint(for: pageURL, youtubeID: videoID),
               let (data, _) = try? await fetch(endpoint, limit: 64 * 1024, mimePrefix: "application/json") {
                embed = try? JSONDecoder().decode(EmbedMetadata.self, from: data)
            } else {
                embed = nil
            }
            let candidates = [pagePoster, alternatePoster, embed?.thumbnail_url, youtubePoster].compactMap { $0 }
            var image: UIImage?
            var attempted = Set<URL>()
            for candidate in candidates {
                guard let posterURL = URL(string: candidate, relativeTo: pageURL)?.absoluteURL,
                      attempted.insert(posterURL).inserted else { continue }
                image = await thumbnail(from: posterURL)
                if image != nil { break }
            }
            guard page != nil || embed != nil || image != nil else { return nil }
            let details = LinkDetails(site: site ?? embed?.provider_name, author: author ?? embed?.author_name,
                                      published: LinkDetails.date(values["article:published_time"] ?? schema?.published),
                                      duration: schema?.duration ?? Int(values["video:duration"] ?? ""))
            let description = values["og:description"] ?? values["twitter:description"]
                ?? schema?.description ?? values["description"]
            let video = isVideo || schema?.isVideo == true || embed?.type == "video"
            metadata = .init(title: pageTitle ?? embed?.title ?? tags?.title, description: description,
                             image: image, isVideo: video, details: details,
                             expiresAt: video && image == nil ? .now.addingTimeInterval(3600) : nil)
        }
        return metadata
    }

    private struct EmbedMetadata: Decodable {
        let type: String?
        let title: String?
        let author_name: String?
        let provider_name: String?
        let thumbnail_url: String?
    }

    private static func embedEndpoint(for page: URL, youtubeID: String?) -> URL? {
        let endpoint: String
        let resource: String
        if let youtubeID {
            endpoint = "https://www.youtube.com/oembed"
            resource = "https://www.youtube.com/watch?v=\(youtubeID)"
        } else if ["www.tiktok.com", "tiktok.com", "m.tiktok.com"].contains(page.host?.lowercased() ?? ""),
                  page.path.contains("/video/") {
            endpoint = "https://www.tiktok.com/oembed"
            var components = URLComponents(url: page, resolvingAgainstBaseURL: false)
            components?.query = nil
            components?.fragment = nil
            guard let canonical = components?.url else { return nil }
            resource = canonical.absoluteString
        } else {
            return nil
        }
        var components = URLComponents(string: endpoint)
        components?.queryItems = [URLQueryItem(name: "url", value: resource), URLQueryItem(name: "format", value: "json")]
        return components?.url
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

private struct LinkDetails: Codable {
    let site: String?
    let author: String?
    let published: Date?
    let duration: Int?

    var byline: String? {
        var parts = [author, published?.formatted(date: .abbreviated, time: .omitted)].compactMap { $0 }
        if let duration, duration > 0 {
            let hours = duration / 3600
            let minutes = duration / 60 % 60
            let seconds = duration % 60
            parts.append(hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
                                   : String(format: "%d:%02d", minutes, seconds))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func date(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withFullDate, .withDashSeparatorInDate]
        return formatter.date(from: value)
    }
}

private struct StructuredLinkMetadata: @unchecked Sendable {
    let fields: [String: Any]

    private var types: [String] {
        (fields["@type"] as? [String] ?? (fields["@type"] as? String).map { [$0] } ?? [])
            .map { $0.split(separator: "/").last.map(String.init) ?? $0 }
    }

    var isVideo: Bool { types.contains("VideoObject") }
    var isArticle: Bool { types.contains { $0.hasSuffix("Article") || $0 == "BlogPosting" } }
    var title: String? { text(fields["headline"]) ?? text(fields["name"]) }
    var description: String? { text(fields["description"]) }
    var published: String? { text(fields["datePublished"]) ?? text(fields["uploadDate"]) }
    var poster: String? { text(fields["thumbnailUrl"]) ?? text(fields["image"], key: "url") }
    var author: String? { text(fields["author"], key: "name") ?? text(fields["creator"], key: "name") }
    var site: String? { text(fields["publisher"], key: "name") }

    var duration: Int? {
        guard let raw = text(fields["duration"]),
              let match = raw.wholeMatch(of: /PT(?:(\d{1,4})H)?(?:(\d{1,4})M)?(?:(\d{1,4})(?:\.\d+)?S)?/) else { return nil }
        let seconds = (match.1.flatMap { Int($0) } ?? 0) * 3600
            + (match.2.flatMap { Int($0) } ?? 0) * 60 + (match.3.flatMap { Int($0) } ?? 0)
        return seconds > 0 ? seconds : nil
    }

    private func text(_ value: Any?, key: String? = nil) -> String? {
        let raw: String?
        if let list = value as? [Any] {
            return list.lazy.compactMap { text($0, key: key) }.first
        } else if let key, let object = value as? [String: Any] {
            raw = object[key] as? String ?? (key == "url" ? object["contentUrl"] as? String : nil)
        } else {
            raw = value as? String
        }
        guard let raw else { return nil }
        let cleaned = PageMetadata.clean(raw)
        return cleaned.isEmpty ? nil : cleaned
    }
}

private struct PageMetadata {
    private static let meta = try? NSRegularExpression(pattern: #"<meta\b[^>]*>"#, options: .caseInsensitive)
    private static let attribute = try? NSRegularExpression(pattern: #"([\w:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)
    private static let titleTag = try? NSRegularExpression(pattern: #"<title\b[^>]*>(.*?)</title\s*>"#,
                                                          options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static let entity = try? NSRegularExpression(pattern: #"&(#(?:x[0-9a-f]+|[0-9]+)|amp|quot|apos|lt|gt|nbsp);"#,
                                                        options: .caseInsensitive)
    private static let jsonLD = try? NSRegularExpression(
        pattern: #"<script\b[^>]*\btype\s*=\s*["']application/ld\+json["'][^>]*>(.*?)</script\s*>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private var entities: [StructuredLinkMetadata] = []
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
        for match in Self.jsonLD?.matches(in: html, range: range) ?? [] {
            guard let jsonRange = Range(match.range(at: 1), in: html),
                  let json = try? JSONSerialization.jsonObject(with: Data(html[jsonRange].utf8)) else { continue }
            let roots = json as? [[String: Any]] ?? (json as? [String: Any]).map { [$0] } ?? []
            for root in roots {
                let entries = [root] + (root["@graph"] as? [[String: Any]] ?? [])
                entities += entries.flatMap { entry in
                    let primary = entry["mainEntity"] as? [String: Any]
                    return [primary, entry].compactMap { $0 }.map(StructuredLinkMetadata.init)
                }
            }
        }
        if let match = Self.titleTag?.firstMatch(in: html, range: range),
           let titleRange = Range(match.range(at: 1), in: html) {
            title = Self.clean(String(html[titleRange]))
        } else {
            title = nil
        }
    }

    func structured(preferVideo: Bool) -> StructuredLinkMetadata? {
        let articles = entities.filter(\.isArticle)
        let videos = entities.filter(\.isVideo)
        if preferVideo { return videos.first }
        return articles.first ?? (videos.count == 1 ? videos.first : nil)
    }

    static func clean(_ text: String) -> String {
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
