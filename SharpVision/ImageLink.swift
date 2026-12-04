import Foundation
import ImageIO

/// Downloads images from links, including X posts.
enum ImageLink {
    private static let maxBytes = 50_000_000
    private static let xHosts: Set = ["x.com", "www.x.com", "mobile.x.com", "twitter.com", "www.twitter.com", "mobile.twitter.com"]

    /// Apps often copy a link as plain text, sometimes after the post's own text.
    static func url(in text: String) -> URL? {
        text.split(whereSeparator: \.isWhitespace).lazy
            .compactMap { URL(string: String($0)) }
            .first { ["http", "https"].contains($0.scheme?.lowercased()) && $0.host() != nil }
    }

    /// `photo` is the 1-based number in links such as /status/123/photo/2.
    static func xPost(_ url: URL) -> (id: String, photo: Int?)? {
        guard xHosts.contains(url.host()?.lowercased() ?? "") else { return nil }
        let parts = url.pathComponents
        guard let status = parts.firstIndex(of: "status"), parts.indices.contains(status + 1) else { return nil }
        let id = parts[status + 1]
        guard !id.isEmpty, id.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let photo = parts.count > status + 3 && parts[status + 2] == "photo" ? Int(parts[status + 3]) : nil
        return (id, photo)
    }

    /// The image URLs behind a link: an X post's photos, or the link itself.
    static func imageURLs(for url: URL) async throws -> [URL] {
        guard let post = xPost(url) else { return [url] }
        // ponytail: the undocumented endpoint behind X's embeds; og:image would give only the first photo, downsized.
        // Move to the official API if X closes it.
        let endpoint = URL(string: "https://cdn.syndication.twimg.com/tweet-result?id=\(post.id)&token=a")!
        let (json, _) = try await URLSession.shared.data(from: endpoint)
        return try photoURLs(json, photo: post.photo)
    }

    static func photoURLs(_ json: Data, photo: Int?) throws -> [URL] {
        struct Post: Decodable {
            struct Media: Decodable {
                let type: String
                let media_url_https: URL
            }
            let __typename: String
            let mediaDetails: [Media]?
        }
        // Unknown posts come back as an HTML page, restricted ones as a tombstone.
        guard let post = try? JSONDecoder().decode(Post.self, from: json), post.__typename == "Tweet" else {
            throw Splat.FormatError("Xの投稿を読み取れません（非公開、削除済み、閲覧制限のある投稿は取得できません）")
        }
        var media = post.mediaDetails ?? []
        if let photo, media.indices.contains(photo - 1) { media = [media[photo - 1]] }
        let urls = media.filter { $0.type == "photo" && $0.media_url_https.host() == "pbs.twimg.com" }
            .map { $0.media_url_https.appending(queryItems: [URLQueryItem(name: "name", value: "orig")]) }
        guard !urls.isEmpty else { throw Splat.FormatError("この投稿には写真がありません") }
        return urls
    }

    /// The URL comes from outside the app, so cap the size and require a decodable image.
    static func download(_ url: URL, referer: URL? = nil) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue(referer?.absoluteString, forHTTPHeaderField: "Referer") // Some hosts block hotlinking.
        let (file, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Splat.FormatError("画像の配信元が取得を拒否しました。別の画像を選んでください")
        }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= maxBytes else { throw Splat.FormatError("画像が大きすぎます（50MBまで）") }
        let data = try Data(contentsOf: file)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else { throw Splat.FormatError("画像として読み込めません") }
        return data
    }
}
