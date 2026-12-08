import TVServices

final class ContentProvider: TVTopShelfContentProvider {
    override func loadTopShelfContent(
        completionHandler: @escaping @Sendable ((any TVTopShelfContent)?) -> Void
    ) {
        completionHandler(makeTopShelfContent())
    }

    private func makeTopShelfContent() -> (any TVTopShelfContent)? {
        let defaults = UserDefaults(suiteName: "group.com.luizhdramos.BoosteroidATV")
        defaults?.set(Date().timeIntervalSince1970, forKey: "boosteroid.topShelfLastLoaded")
        guard let data = defaults?.data(forKey: "boosteroid.continuePlaying"),
              let games = try? JSONDecoder().decode([TopShelfGame].self, from: data),
              !games.isEmpty else {
            defaults?.set("missing-or-undecodable-games", forKey: "boosteroid.topShelfStatus")
            defaults?.synchronize()
            return nil
        }
        defaults?.set("loaded-\(games.count)-games", forKey: "boosteroid.topShelfStatus")
        defaults?.synchronize()

        let items = games.prefix(4).map { game in
            let item = TVTopShelfSectionedItem(identifier: game.id)
            item.title = game.title
            item.imageShape = .hdtv
            let localArtwork = game.localArtwork.flatMap { filename in
                FileManager.default.containerURL(
                    forSecurityApplicationGroupIdentifier: "group.com.luizhdramos.BoosteroidATV"
                )?.appendingPathComponent(filename)
            }
            if let artwork = localArtwork ?? game.artwork.flatMap(URL.init(string:)) {
                item.setImageURL(artwork, for: .screenScale1x)
                item.setImageURL(artwork, for: .screenScale2x)
            }
            if let url = URL(string: "boosteroidtv://play/\(game.id)") {
                item.displayAction = TVTopShelfAction(url: url)
                item.playAction = TVTopShelfAction(url: url)
            }
            return item
        }
        let section = TVTopShelfItemCollection(items: items)
        section.title = "Favorites"
        return TVTopShelfSectionedContent(sections: [section])
    }
}

private struct TopShelfGame: Codable {
    let id: String
    let title: String
    let artwork: String?
    let localArtwork: String?
}
