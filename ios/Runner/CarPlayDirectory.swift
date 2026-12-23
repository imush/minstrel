import Foundation

/// One entry in CarPlay's lists, as the Dart car library describes it.
struct CarNode {
  let id: String
  let title: String
  let indexKey: String?
  let subtitle: String?
  let art: URL?
  let browsable: Bool
  let playable: Bool
  let current: Bool

  init?(_ map: [String: Any]) {
    guard let id = map["id"] as? String, let title = map["title"] as? String else { return nil }
    self.id = id
    self.title = title
    indexKey = map["indexKey"] as? String
    subtitle = map["subtitle"] as? String
    art = (map["art"] as? String).flatMap(URL.init(string:))
    browsable = map["browsable"] as? Bool ?? false
    playable = map["playable"] as? Bool ?? false
    current = map["current"] as? Bool ?? false
  }
}

/// One preference on the phone. A more restrictive car only clamps it
/// for this connection, without changing the saved choice.
struct CarPlayLimits: Equatable {
  static let standard = 100
  /// Even 100 rows is several screens in a small car display.
  static let choices = [50, standard, 200, 300]
  private static let key = "carPlayListLimit"
  let maximum: Int
  let options: [Int]
  let selected: Int

  init(maximum: Int, defaults: UserDefaults = .standard) {
    self.maximum = max(1, maximum)
    var options = Self.choices.filter { $0 <= maximum }
    if self.maximum < Self.choices.last!, options.last != self.maximum {
      options.append(self.maximum)
    }
    self.options = options
    let saved = defaults.integer(forKey: Self.key)
    if saved > 0 {
      selected = options.last(where: { $0 <= saved }) ?? options[0]
    } else {
      // Until one is chosen: the option nearest half of what this car
      // shows, the smaller on a tie. 500 gives 200; 150 gives 50.
      let half = Double(self.maximum) / 2
      selected = options.min { abs(Double($0) - half) < abs(Double($1) - half) } ?? options[0]
    }
  }

  func save(_ choice: Int, defaults: UserDefaults = .standard) {
    if options.contains(choice) { defaults.set(choice, forKey: Self.key) }
  }
}

/// A snapshot of one server folder. Changing filters never browses again.
/// Slices retain the original node IDs, including repeated playlist entries.
struct CarPlayDirectory {
  struct Group {
    let label: String
    let rows: ArraySlice<CarNode>

    /// The alphabet of a non-Latin letter range, such as Cyrillic, whose
    /// letters (А–С) can look Latin. Set only on ranges in one alphabet;
    /// numbered pages and More stay neutral.
    var script: String? = nil

    /// The label with its alphabet, as titles show it: "Cyrillic А–С".
    var name: String { script.map { "\($0) \(label)" } ?? label }
  }

  let node: CarNode
  private let all: [CarNode]
  let hasFolders: Bool
  private let alphabetical: Bool
  private var path: [Group] = []
  private(set) var showingList = false

  init(node: CarNode, rows: [CarNode]) {
    self.node = node
    all = rows
    hasFolders = rows.contains(where: \.browsable)
    alphabetical = rows.allSatisfy { $0.indexKey != nil }
  }

  var rows: ArraySlice<CarNode> { path.last?.rows ?? all[...] }
  func offersFilter(_ limits: CarPlayLimits) -> Bool {
    // From the smallest choice, so the Limit button is there to lower it.
    alphabetical && all.count > min(CarPlayLimits.choices[0], limits.maximum)
  }
  var filtered: Bool { !path.isEmpty }

  var title: String {
    if let group = path.last {
      return "\(node.title) · \(group.name) · \(rows.count) of \(all.count)"
    }
    return "\(node.title) · \(all.count)"
  }

  enum Action {
    case select(Group), list, back, reset
  }

  func applying(_ action: Action) -> Self {
    var next = self
    next.showingList = false
    switch action {
    case .select(let group): next.path.append(group)
    case .list: next.showingList = true
    case .back:
      if !showingList { _ = next.path.popLast() }
    case .reset: next.path.removeAll()
    }
    return next
  }

  /// Tracks, mixed folders and menus with shortcuts keep their original
  /// order. Only split those when the car would otherwise hide rows.
  func groups(_ limits: CarPlayLimits, slots: Int) -> [Group] {
    let limit = alphabetical ? limits.selected : limits.maximum
    guard rows.count > limit, !(showingList && rows.count <= limits.maximum) else { return [] }
    let slots = max(2, slots)
    guard alphabetical else { return numbered(rows, limit: limit, slots: slots) }

    let sorted = filtered ? rows : all.sorted { $0.indexKey! < $1.indexKey! }[...]
    let first = sorted.first!.indexKey!
    let last = sorted.last!.indexKey!
    guard first != last else { return numbered(sorted, limit: limit, slots: slots) }

    // Skip common prefixes in one step, even for thousands of similar names.
    let length = first.commonPrefix(with: last).count + 1
    var letters: [Group] = []
    var start = sorted.startIndex
    while start < sorted.endIndex {
      let prefix = sorted[start].indexKey!.prefix(length)
      var end = start + 1
      while end < sorted.endIndex, sorted[end].indexKey!.prefix(length) == prefix { end += 1 }
      letters.append(Group(label: String(prefix), rows: sorted[start..<end], script: Self.scriptName(String(prefix))))
      start = end
    }

    // Keep familiar boundaries when increasing the limit, unless doing so
    // would require another screen. A large letter can stand on its own.
    var ranges = pack(letters, in: sorted, limit: min(limit, CarPlayLimits.standard))
    if limit > CarPlayLimits.standard {
      ranges = pack(ranges, in: sorted, limit: limit)
      if ranges.count > slots { ranges = pack(letters, in: sorted, limit: limit) }
    }
    guard ranges.count > slots else { return ranges }
    // Fewer tiles than ranges: merge neighbours, but within one alphabet,
    // giving each alphabet tiles in proportion to its ranges.
    let segments = Self.segments(ranges)
    if segments.count > slots {
      // More alphabets than tiles: one tile each for the first, and the
      // last tile holds the rest, which opens the same way.
      let own = segments.prefix(slots - 1).map { merged($0, in: sorted) }
      let rest = segments[slots - 1].first!.rows.startIndex
      return own + [Group(label: "More", rows: sorted[rest..<sorted.endIndex])]
    }
    var shares = Array(repeating: 1, count: segments.count)
    for _ in segments.count..<slots {
      let candidates = segments.indices.filter { shares[$0] < segments[$0].count }
      guard let next = candidates.max(by: {
        Double(segments[$0].count) / Double(shares[$0]) < Double(segments[$1].count) / Double(shares[$1])
      }) else { break }
      shares[next] += 1
    }
    return zip(segments, shares).flatMap { segment, share in evenly(segment, slots: share, in: sorted) }
  }

  private func evenly(_ ranges: ArraySlice<Group>, slots: Int, in sorted: ArraySlice<CarNode>) -> [Group] {
    let count = ranges.count
    return (0..<min(slots, count)).map { i in
      let start = ranges.startIndex + i * count / min(slots, count)
      let end = ranges.startIndex + (i + 1) * count / min(slots, count)
      return merged(ranges[start..<end], in: sorted)
    }
  }

  /// Runs of neighbouring groups in the same alphabet.
  private static func segments(_ groups: [Group]) -> [ArraySlice<Group>] {
    guard !groups.isEmpty else { return [] }
    var result: [ArraySlice<Group>] = []
    var start = 0
    for i in 1...groups.count where i == groups.count || script(groups[i]) != script(groups[start]) {
      result.append(groups[start..<i])
      start = i
    }
    return result
  }

  private static func script(_ group: Group) -> Int { group.rows.first?.indexKey.map(scriptID) ?? 0 }

  /// 0 for Latin letters, digits and symbols (keys starting with #),
  /// otherwise one number per alphabet.
  static func scriptID(_ key: String) -> Int {
    guard let scalar = key.unicodeScalars.first else { return 0 }
    let value = Int(scalar.value)
    if value < 0x370 { return 0 }
    for (i, script) in scripts.enumerated() where script.ranges.contains(where: { $0.contains(value) }) {
      return i + 1
    }
    return 0x10000 + (value >> 8)
  }

  static func scriptName(_ key: String) -> String? {
    let id = scriptID(key)
    return id > 0 && id <= scripts.count ? scripts[id - 1].name : nil
  }

  /// Han spans several Unicode blocks; listing it keeps it one alphabet.
  private static let scripts: [(name: String, ranges: [ClosedRange<Int>])] = [
    ("Greek", [0x370...0x3FF, 0x1F00...0x1FFF]),
    ("Cyrillic", [0x400...0x52F]),
    ("Armenian", [0x530...0x58F]),
    ("Hebrew", [0x590...0x5FF]),
    ("Arabic", [0x600...0x6FF, 0x750...0x77F]),
    ("Devanagari", [0x900...0x97F]),
    ("Thai", [0xE00...0xE7F]),
    ("Hangul", [0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF]),
    ("Kana", [0x3040...0x30FF]),
    ("Han", [0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FFFF]),
  ]

  /// Combine adjacent letters without splitting one that already fits.
  private func pack(_ groups: [Group], in sorted: ArraySlice<CarNode>, limit: Int) -> [Group] {
    var result: [Group] = []
    var start = 0
    while start < groups.count {
      var end = start + 1
      let lower = groups[start].rows.startIndex
      let script = Self.script(groups[start])
      while end < groups.count, groups[end].rows.endIndex - lower <= limit, Self.script(groups[end]) == script {
        end += 1
      }
      // Avoid a tiny final group when its neighbour can give up a letter.
      if end > start + 1, end < groups.count, Self.script(groups[end]) == script {
        let boundary = groups[end - 1].rows.startIndex
        let tail = sorted.endIndex - boundary
        if tail <= limit, sorted.endIndex - groups[end].rows.startIndex < boundary - lower {
          end -= 1
        }
      }
      result.append(merged(groups[start..<end], in: sorted))
      start = end
    }
    return result
  }

  private func merged(_ groups: ArraySlice<Group>, in sorted: ArraySlice<CarNode>) -> Group {
    let first = groups.first!, last = groups.last!
    if groups.count == 1 { return first }
    let left = first.rows.first!.indexKey!, right = last.rows.last!.indexKey!
    let width = left.commonPrefix(with: right).count + 1
    let script = groups.allSatisfy { $0.script == first.script } ? first.script : nil
    return Group(label: "\(left.prefix(width))–\(right.prefix(width))",
                 rows: sorted[first.rows.startIndex..<last.rows.endIndex], script: script)
  }

  private func numbered(_ rows: ArraySlice<CarNode>, limit: Int, slots: Int) -> [Group] {
    let size = max(limit, (rows.count + slots - 1) / slots)
    return stride(from: rows.startIndex, to: rows.endIndex, by: size).map { start in
      let end = min(start + size, rows.endIndex)
      return Group(label: "\(start + 1)–\(end)", rows: rows[start..<end])
    }
  }
}
