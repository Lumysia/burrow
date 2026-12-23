struct PageChanges<Item: Identifiable> {
    private var latest: [Item.ID: Item?] = [:]

    mutating func begin() { latest = [:] }

    mutating func note(_ item: Item) { latest.updateValue(item, forKey: item.id) }

    mutating func noteRemoval(of id: Item.ID) { latest.updateValue(nil, forKey: id) }

    func applied(to page: [Item]) -> [Item] {
        page.compactMap { item in
            if let change = latest[item.id] { change } else { item }
        }
    }
}
