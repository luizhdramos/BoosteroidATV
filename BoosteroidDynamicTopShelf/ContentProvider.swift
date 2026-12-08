//
//  ContentProvider.swift
//  BoosteroidDynamicTopShelf
//
//

import TVServices
import UIKit

final class ContentProvider: TVTopShelfContentProvider {

    override func loadTopShelfContent() async -> (any TVTopShelfContent)? {
        await makeTopShelfContent()
    }

    private func makeTopShelfContent() async -> (any TVTopShelfContent)? {
        let defaults = UserDefaults(suiteName: "group.com.luizhdramos.BoosteroidATV")
        defaults?.set(Date().timeIntervalSince1970, forKey: "boosteroid.topShelfLastLoaded")

        guard let data = defaults?.data(forKey: "boosteroid.continuePlaying"),
              let games = try? JSONDecoder().decode([TopShelfGame].self, from: data),
              !games.isEmpty else {
            defaults?.set("missing-or-undecodable-games", forKey: "boosteroid.topShelfStatus")
            return nil
        }

        var items: [TVTopShelfSectionedItem] = []
        for game in games.prefix(4) {
            let item = TVTopShelfSectionedItem(identifier: game.id)
            item.title = game.title
            item.imageShape = .hdtv

            if let artwork = await resolvedArtworkURL(for: game) {
                item.setImageURL(artwork, for: .screenScale1x)
                item.setImageURL(artwork, for: .screenScale2x)
            }

            if let url = URL(string: "boosteroidtv://play/\(game.id)") {
                let action = TVTopShelfAction(url: url)
                item.displayAction = action
                item.playAction = action
            }
            items.append(item)
        }

        defaults?.set("loaded-\(items.count)-games", forKey: "boosteroid.topShelfStatus")
        let section = TVTopShelfItemCollection(items: items)
        section.title = "Continue Playing"
        return TVTopShelfSectionedContent(sections: [section])
    }

    private func resolvedArtworkURL(for game: TopShelfGame) async -> URL? {
        let defaults = UserDefaults(suiteName: "group.com.luizhdramos.BoosteroidATV")
        let statusKey = "boosteroid.topShelfArtworkStatus-\(game.id)"
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.com.luizhdramos.BoosteroidATV"
        ) else {
            defaults?.set("no-app-group-container", forKey: statusKey)
            return nil
        }
        let cacheDirectory = container.appendingPathComponent("Library/Caches", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true
        )

        if let filename = game.localArtwork {
            let localURL = cacheDirectory.appendingPathComponent(filename)
            if FileManager.default.fileExists(atPath: localURL.path) {
                if let artwork = game.artwork, !artwork.isEmpty {
                    let safeID = game.id.map { $0.isLetter || $0.isNumber ? $0 : "-" }
                    let versionedURL = cacheDirectory.appendingPathComponent(
                        "topshelf-\(String(safeID))-\(artworkCacheKey(artwork)).jpg"
                    )
                    if localURL != versionedURL {
                        if !FileManager.default.fileExists(atPath: versionedURL.path) {
                            try? FileManager.default.copyItem(at: localURL, to: versionedURL)
                        }
                        if FileManager.default.fileExists(atPath: versionedURL.path) {
                            return versionedURL
                        }
                    }
                }
                return localURL
            }
        }

        guard let artwork = game.artwork, !artwork.isEmpty,
              var components = URLComponents(string: artwork) else {
            defaults?.set("missing-url", forKey: statusKey)
            return nil
        }

        var queryItems = components.queryItems ?? []
        queryItems.removeAll { $0.name == "format" }
        queryItems.append(URLQueryItem(name: "format", value: "jpeg"))
        components.queryItems = queryItems
        guard let remoteURL = components.url else { return nil }

        var request = URLRequest(url: remoteURL)
        request.setValue(
            "Mozilla/5.0 (AppleTV; CPU OS 26_5 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("image/avif,image/webp,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")

        let data: Data
        do {
            let result = try await URLSession.shared.data(for: request)
            guard let response = result.1 as? HTTPURLResponse,
                  (200...299).contains(response.statusCode) else {
                let status = (result.1 as? HTTPURLResponse)?.statusCode ?? -1
                defaults?.set("http-\(status)", forKey: statusKey)
                return nil
            }
            data = result.0
        } catch {
            defaults?.set("network-\(error.localizedDescription)", forKey: statusKey)
            return nil
        }

        guard let image = UIImage(data: data),
              let jpeg = image.centerCroppedToHDTV().jpegData(compressionQuality: 0.9) else {
            defaults?.set("invalid-image", forKey: statusKey)
            return nil
        }
        let safeID = game.id.map { $0.isLetter || $0.isNumber ? $0 : "-" }
        let localURL = cacheDirectory.appendingPathComponent(
            "topshelf-\(String(safeID))-\(artworkCacheKey(artwork)).jpg"
        )
        do {
            try jpeg.write(to: localURL, options: .atomic)
        } catch {
            defaults?.set("write-\(error.localizedDescription)", forKey: statusKey)
            return nil
        }
        defaults?.set("cached", forKey: statusKey)
        return localURL
    }

    private func artworkCacheKey(_ value: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}

private extension UIImage {
    func centerCroppedToHDTV() -> UIImage {
        let targetRatio: CGFloat = 16.0 / 9.0
        let sourceRatio = size.width / size.height
        var crop = CGRect(origin: .zero, size: size)
        if sourceRatio > targetRatio {
            crop.size.width = size.height * targetRatio
            crop.origin.x = (size.width - crop.size.width) / 2
        } else if sourceRatio < targetRatio {
            crop.size.height = size.width / targetRatio
            crop.origin.y = (size.height - crop.size.height) / 2
        }
        guard let cgImage, let cropped = cgImage.cropping(to: crop.applying(
            CGAffineTransform(scaleX: scale, y: scale)
        )) else { return self }
        return UIImage(cgImage: cropped, scale: scale, orientation: imageOrientation)
    }
}

private struct TopShelfGame: Codable {
    let id: String
    let title: String
    let artwork: String?
    let localArtwork: String?
}
