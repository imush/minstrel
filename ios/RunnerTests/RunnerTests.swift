import Foundation
import XCTest

@testable import Minstrel

final class RunnerTests: XCTestCase {
  private let suite = "CarPlayTests.\(UUID().uuidString)"
  private lazy var defaults = UserDefaults(suiteName: suite)!

  /// The tests are written for a limit of 100; the default follows the car.
  override func setUp() {
    super.setUp()
    CarPlayLimits(maximum: 500, defaults: defaults).save(CarPlayLimits.standard, defaults: defaults)
  }

  override func tearDown() {
    defaults.removePersistentDomain(forName: suite)
    super.tearDown()
  }

  private func limits(_ maximum: Int = 500) -> CarPlayLimits {
    CarPlayLimits(maximum: maximum, defaults: defaults)
  }

  private func directory(_ names: [String], ordered: Bool = false) -> CarPlayDirectory {
    let node = CarNode(["id": "c|server|artists", "title": "Artists"])!
    let rows = names.enumerated().map { index, name -> CarNode in
      var row: [String: Any] = ["id": "\(index)", "title": name, "browsable": !ordered]
      if !ordered { row["indexKey"] = name.uppercased() }
      return CarNode(row)!
    }
    return CarPlayDirectory(node: node, rows: rows)
  }

  func testArtistsOpenDirectlyAndRegroupWithoutChangingTheSelection() {
    let counts = [5, 47, 22, 39, 45, 18, 14, 12, 11, 14, 29, 9, 17, 46, 11, 7, 33, 5, 31, 56, 40, 9, 7, 12, 4, 2, 1]
    let names = zip("#ABCDEFGHIJKLMNOPQRSTUVWXYZ", counts).flatMap { letter, count in
      (0..<count).map { "\(letter)\($0)" }
    }
    let artists = directory(names.reversed())
    let groups = artists.groups(limits(), slots: 8)
    XCTAssertEqual(groups.map(\.label), ["#–B", "C–D", "E–J", "K–O", "P–R", "S", "T–Z"])
    XCTAssertEqual(groups.map(\.rows.count), [74, 84, 98, 90, 69, 56, 75])
    guard let s = groups.first(where: { $0.label == "S" }) else { return XCTFail("No S") }
    let filtered = artists.applying(.select(s))
    XCTAssertEqual(filtered.title, "Artists · S · 56 of 546")
    XCTAssertTrue(filtered.groups(limits(), slots: 8).isEmpty)
    XCTAssertTrue(filtered.rows.allSatisfy { $0.title.hasPrefix("S") })
    limits().save(300, defaults: defaults)
    let reset = filtered.applying(.reset)
    XCTAssertEqual(reset.rows.map(\.title), Array(names.reversed()))
    XCTAssertEqual(reset.groups(limits(), slots: 8).map(\.label), ["#–J", "K–Z"])
    XCTAssertEqual(reset.groups(limits(), slots: 8).map(\.rows.count), [256, 290])
  }

  func testGroupsNeverCrossAlphabets() {
    let latin = "STUVWXYZ".flatMap { letter in (0..<12).map { "\(letter)\($0)" } }
    let cyrillic = ["АГАТА", "БАХ", "СПЛИН", "ЯБЛОКО"]
    let artists = directory(latin + cyrillic + ["ΩMEGA"])
    let groups = artists.groups(limits(), slots: 8)
    XCTAssertEqual(groups.map(\.label), ["S–Z", "Ω", "А–Я"])
    XCTAssertEqual(groups.map(\.script), [nil, "Greek", "Cyrillic"])
    let filtered = artists.applying(.select(groups[2]))
    XCTAssertEqual(filtered.title, "Artists · Cyrillic А–Я · 4 of 101")

    // With more ranges than tiles, merging still stops at the alphabet.
    let many = "ABCDEFGHIJKLMNOPQRSTUVWXYZ".flatMap { letter in (0..<60).map { "\(letter)\($0)" } }
    let russian = "АБВГДЕЖЗИК".flatMap { letter in (0..<60).map { "\(letter)\($0)" } }
    let mixed = directory(many + russian).groups(limits(), slots: 8)
    XCTAssertEqual(mixed.count, 8)
    for group in mixed {
      let scripts = Set(group.rows.map { CarPlayDirectory.scriptID($0.indexKey!) })
      XCTAssertEqual(scripts.count, 1, group.label)
    }
    XCTAssertEqual(mixed.last?.script, "Cyrillic")

    // More alphabets than tiles: the last tile holds the rest. The keys are
    // what Dart's fastScrollKey sends: uncased letters stay letters.
    let starts = ["A", "Ω", "Б", "Ա", "א", "ب", "क", "ก", "가", "あ", "中"]
    let scripts = directory(starts.flatMap { start in (0..<20).map { "\(start)\($0)" } })
    let tiles = scripts.groups(limits(), slots: 8)
    XCTAssertEqual(tiles.count, 8)
    XCTAssertEqual(tiles.map(\.script), [nil, "Greek", "Cyrillic", "Armenian", "Hebrew", "Arabic", "Devanagari", nil])
    XCTAssertEqual(tiles.last?.label, "More")
    XCTAssertEqual(tiles.last?.rows.count, 80)
    for group in tiles.dropLast() {
      XCTAssertEqual(Set(group.rows.map { CarPlayDirectory.scriptID($0.indexKey!) }).count, 1, group.label)
    }
    // Kana and Han are separate alphabets, and all of Han is one.
    XCTAssertNotEqual(CarPlayDirectory.scriptID("あ"), CarPlayDirectory.scriptID("中"))
    XCTAssertEqual(CarPlayDirectory.scriptID("一"), CarPlayDirectory.scriptID("龍"))
  }

  func testNumberedPagesNameNoAlphabet() {
    let node = CarNode(["id": "c|server|mixed", "title": "Mixed"])!
    let folder = CarNode(["id": "0", "title": "Яблоко", "browsable": true, "indexKey": "ЯБЛОКО"])!
    let tracks = (1..<30).map { CarNode(["id": "\($0)", "title": "Track \($0)", "playable": true])! }
    let pages = CarPlayDirectory(node: node, rows: [folder] + tracks).groups(limits(12), slots: 8)
    XCTAssertFalse(pages.isEmpty)
    XCTAssertTrue(pages.allSatisfy { $0.script == nil }, pages.map(\.label).joined(separator: " "))
  }

  func testLimitFollowsTheCarWithoutOverwritingThePreference() {
    XCTAssertEqual(limits().options, [50, 100, 200, 300])
    XCTAssertEqual(limits(150).options, [50, 100, 150])
    XCTAssertEqual(limits(12).options, [12])
    XCTAssertEqual(limits(2000).options, [50, 100, 200, 300])
    // Until chosen, the option nearest half of the car's own limit.
    defaults.removePersistentDomain(forName: suite)
    XCTAssertEqual(limits().selected, 200)
    XCTAssertEqual(limits(150).selected, 50)
    XCTAssertEqual(limits(2000).selected, 300)
    XCTAssertEqual(limits(12).selected, 12)
    limits().save(300, defaults: defaults)
    XCTAssertEqual(limits(150).selected, 150)
    limits(150).save(500, defaults: defaults)
    XCTAssertEqual(limits().selected, 300)
    XCTAssertEqual(limits(12).selected, 12)
    limits().save(50, defaults: defaults)
    XCTAssertEqual(limits().selected, 50)
  }

  func testSubdivideOnlyOversizedLettersAndReturnOneLevel() {
    let names = Array(repeating: "Sc", count: 100) + ["St"]
    let root = directory(names + ["A", "Z"])
    let groups = root.groups(limits(), slots: 8)
    guard let s = groups.first(where: { $0.label == "S" }) else { return XCTFail("No S") }
    let second = root.applying(.select(s))
    let parts = second.groups(limits(), slots: 8)
    XCTAssertEqual(parts.map(\.label), ["SC", "ST"])
    guard let sc = parts.first else { return XCTFail("No SC") }
    let leaf = second.applying(.select(sc))
    XCTAssertTrue(leaf.groups(limits(), slots: 8).isEmpty)
    XCTAssertEqual(leaf.applying(.back).title, second.title)
    XCTAssertEqual(leaf.applying(.reset).title, root.title)
    let list = second.applying(.list)
    XCTAssertTrue(list.groups(limits(), slots: 8).isEmpty)
    XCTAssertEqual(list.rows.count, 101)
    XCTAssertEqual(list.applying(.back).groups(limits(), slots: 8).count, 2)
    XCTAssertFalse(list.groups(limits(100), slots: 8).isEmpty)
  }

  func testEveryOccurrenceIsReachableEvenWithTinyLimitsAndIdenticalNames() {
    let names = (0..<2317).map { "Common prefix \($0 % 97)" }
    let car = limits(12)
    func collect(_ folder: CarPlayDirectory) -> [String] {
      let groups = folder.groups(car, slots: 8)
      if groups.isEmpty {
        XCTAssertLessThanOrEqual(folder.rows.count, car.maximum)
        return folder.rows.map(\.id)
      }
      XCTAssertLessThanOrEqual(groups.count, 8)
      guard groups.count > 1 else { XCTFail("Filter did not narrow the result"); return [] }
      return groups.flatMap { collect(folder.applying(.select($0))) }
    }
    let ids = names.indices.map(String.init)
    XCTAssertEqual(collect(directory(names)).sorted(), ids.sorted())
    XCTAssertEqual(collect(directory(names, ordered: true)), ids)
    let short = directory(["Z", "C", "A"])
    XCTAssertFalse(short.offersFilter(car))
    XCTAssertTrue(short.groups(car, slots: 8).isEmpty)
    XCTAssertEqual(short.rows.map(\.title), ["Z", "C", "A"])
  }
}
