import SwiftUI
import Photos
import UIKit

struct LocalSource {
    let base: URL
    init?(_ link: URL) {
        guard link.scheme == "jie-live-photo", link.host == "import",
              let s = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems?.first(where: {$0.name == "source"})?.value,
              let url = URL(string: s), let host = url.host, let port = url.port,
              (1024...65535).contains(port), url.absoluteString == s,
              s == "http://\(host):\(port)\(url.path(percentEncoded: true))",
              url.path(percentEncoded: true).range(of: #"^/[a-zA-Z0-9_-]{32}/$"#, options: .regularExpression) != nil else { return nil }
        let parts = host.components(separatedBy: ".").compactMap { UInt8($0) }
        guard parts.count == 4, parts.map({String($0)}).joined(separator: ".") == host,
              parts[0] == 10 || (parts[0] == 192 && parts[1] == 168) ||
              (parts[0] == 172 && (16...31).contains(parts[1])) else { return nil }
        base = url
    }
}

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct Pair {
    let photo: Data
    let movie: Data
    let draft: String
    var headline: String { String(draft.prefix { !$0.isNewline }) }
    var caption: String { String(draft.drop(while: { !$0.isNewline }).drop(while: { $0.isNewline })) }

    static func fetch(_ source: LocalSource) async throws -> Pair {
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        func read(_ file: String, _ mime: String, _ limit: Int) async throws -> Data {
            let request = URLRequest(url: source.base.appendingPathComponent(file), timeoutInterval: 20)
            let (stream, response) = try await session.bytes(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, response.mimeType == mime,
                  (1...Int64(limit)).contains(response.expectedContentLength) else { throw URLError(.badServerResponse) }
            var data = Data()
            data.reserveCapacity(Int(response.expectedContentLength))
            for try await byte in stream {
                guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
                data.append(byte)
            }
            guard data.count == Int(response.expectedContentLength) else { throw URLError(.cannotDecodeContentData) }
            return data
        }
        let jpg = try await read("Live.JPG", "image/jpeg", 10000000)
        let mov = try await read("Live.MOV", "video/quicktime", 60000000)
        let text = try await read("draft.txt", "text/plain", 500000)
        let raw = String(decoding: jpg, as: UTF8.self)
        guard let range = raw.range(of: #"[A-F0-9]{8}-(?:[A-F0-9]{4}-){3}[A-F0-9]{12}"#, options: .regularExpression),
              mov.range(of: Data(raw[range].utf8)) != nil,
              mov.range(of: Data("com.apple.quicktime.still-image-time".utf8)) != nil,
              UIImage(data: jpg) != nil else { throw URLError(.cannotDecodeContentData) }
        return Pair(photo: jpg, movie: mov, draft: String(decoding: text, as: UTF8.self).replacingOccurrences(of: "\u{feff}", with: ""))
    }
    func save() async throws {
        guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else { throw URLError(.noPermissionsToReadFile) }
        try await PHPhotoLibrary.shared().performChanges {
            let asset = PHAssetCreationRequest.forAsset()
            let still = PHAssetResourceCreationOptions()
            still.originalFilename = "Live.JPG"
            let motion = PHAssetResourceCreationOptions()
            motion.originalFilename = "Live.MOV"
            asset.addResource(with: .photo, data: photo, options: still)
            asset.addResource(with: .pairedVideo, data: movie, options: motion)
        }
    }
}

@main
struct Receiver: App {
    @State private var source: LocalSource?
    @State private var pair: Pair?
    @State private var status = "请用相机扫码，在生产台接收页点「打开实况接收器」。"
    @State private var busy = false
    @State private var saved = false

    @MainActor private func copyText(_ text: String, _ label: String) {
        UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
        status = "已复制\(label)。" + (saved ? "请到抖音相册选实况照片。" : "照片尚未保存。")
    }

    var body: some Scene {
        WindowGroup {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("生产台 · 实况照片").font(.title.bold())
                    Text(status)
                    if busy { ProgressView() }
                    if let item = pair {
                        if let image = UIImage(data: item.photo) {
                            Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 310)
                        }
                        if !saved {
                            Button("保存为一张实况照片") {
                                busy = true
                                Task {
                                    defer { busy = false }
                                    do {
                                        try await item.save()
                                        saved = true
                                        status = "已写入「照片」。请检查 LIVE 标记并长按确认动态效果。"
                                    } catch {
                                        status = "未能写入，请检查添加照片权限和配对素材。\(error.localizedDescription)"
                                    }
                                }
                            }.buttonStyle(.borderedProminent)
                        }
                        Button("一起复制标题和正文") { copyText(item.draft, "标题和正文") }
                            .buttonStyle(.borderedProminent)
                        HStack {
                            Button("复制标题") { copyText(item.headline, "标题") }.disabled(item.headline.isEmpty)
                            Button("复制正文和话题") { copyText(item.caption, "正文和话题") }.disabled(item.caption.isEmpty)
                        }.buttonStyle(.bordered)
                        Text(item.draft).textSelection(.enabled)
                    } else if let origin = source, !busy {
                        Button("接收并保存到相册") {
                            busy = true
                            status = "正在接收素材…"
                            Task {
                                defer { busy = false }
                                do {
                                    let incoming = try await Pair.fetch(origin)
                                    pair = incoming
                                    status = "正在将配对素材写入相册…"
                                    do {
                                        try await incoming.save()
                                        saved = true
                                        status = "已写入「照片」。请检查 LIVE 标记并长按确认动态效果。"
                                    } catch {
                                        status = "未能写入，请检查添加照片权限和配对素材。\(error.localizedDescription)"
                                    }
                                } catch {
                                    status = "接收失败。请检查本地网络权限、二维码有效期，或重新生成实况。"
                                }
                            }
                        }.buttonStyle(.borderedProminent)
                    }
                }.disabled(busy).padding(24)
            }.tint(.purple).onOpenURL { link in
                guard !busy else { return }
                source = LocalSource(link)
                pair = nil
                saved = false
                status = source == nil ? "链接无效，请重新扫码。" : "请确认 \(source?.base.host ?? "") 是你的电脑。"
            }
        }
    }
}
