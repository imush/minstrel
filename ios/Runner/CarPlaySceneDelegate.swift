import CarPlay
import UIKit

/// The CarPlay screen: Recent, Library and Queue over the Dart car library,
/// which keeps it to audio. Playback itself is the app's usual Now Playing.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate,
  CPNowPlayingTemplateObserver, CPTabBarTemplateDelegate {
  private let bridge = CarPlayBridge.shared
  private var interface: CPInterfaceController?
  private var tabBar: CPTabBarTemplate?
  /// The tab lists, by node id, so they can be refreshed in place.
  private var tabs: [String: CPListTemplate] = [:]
  private weak var queueList: CPListTemplate?
  private let images = NSCache<NSURL, UIImage>()
  private var pending: [URL: [CPListItem]] = [:]
  private var session: URLSession?

  func templateApplicationScene(
    _ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController
  ) {
    interface = interfaceController
    session = URLSession(configuration: .ephemeral)
    images.countLimit = 120
    let playing = CPNowPlayingTemplate.shared
    playing.add(self)
    playing.upNextTitle = "Queue"
    playing.isUpNextButtonEnabled = false
    bridge.connected = true
    bridge.onChanged = { [weak self] id in self?.changed(id) }
    bridge.onModes = { [weak self] in self?.showModes() }
    showModes()
    let tabBar = CPTabBarTemplate(templates: [loadingList()])
    tabBar.delegate = self
    self.tabBar = tabBar
    interfaceController.setRootTemplate(tabBar, animated: false, completion: nil)
    loadTabs()
  }

  func templateApplicationScene(
    _ scene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController
  ) {
    guard interface === interfaceController else { return }
    CPNowPlayingTemplate.shared.remove(self)
    session?.invalidateAndCancel()
    session = nil
    pending.removeAll()
    images.removeAllObjects()
    queueList = nil
    bridge.connected = false
    bridge.onChanged = nil
    bridge.onModes = nil
    interface = nil
    tabBar = nil
    tabs = [:]
    // A step cut off mid-transition may never hear back; release the queue
    // so the steps still waiting run, find no interface and finish at once.
    // Its late answer, if any, belongs to an old generation and is ignored.
    navigationGeneration += 1
    navigating = false
    nextNavigation()
  }

  private func changed(_ id: String) {
    if id.isEmpty {
      loadTabs()
    } else {
      if let list = tabs[id], id != "queue" || tabBar?.selectedTemplate === list { fill(list, id) }
      if id == "queue", let queueList { fill(queueList, id) }
      if id.hasPrefix("c|"), let interface {
        for case let list as CPListTemplate in interface.templates where (list.userInfo as? String) == id {
          fill(list, id)
        }
      }
    }
  }

  private func loadTabs() {
    bridge.nodes("roots") { [weak self, weak tabBar] roots in
      guard let self, let tabBar, self.tabBar === tabBar, !roots.isEmpty else { return }
      var tabs: [String: CPListTemplate] = [:]
      let templates = roots.map { root -> CPListTemplate in
        let list = self.tabs[root.id] ?? self.list(for: root)
        list.tabTitle = root.title
        let icon = ["history": "clock", "queue": "list.bullet"][root.id] ?? "music.note.list"
        list.tabImage = UIImage(systemName: icon)
        tabs[root.id] = list
        return list
      }
      let fresh = templates.filter { list in !self.tabs.values.contains { $0 === list } }
      self.tabs = tabs
      CPNowPlayingTemplate.shared.isUpNextButtonEnabled = tabs["queue"] != nil
      tabBar.updateTemplates(templates)
      for (id, list) in tabs where id != "queue" && fresh.contains(where: { $0 === list }) {
        self.fill(list, id)
      }
    }
  }

  // Don't download a long queue's covers just because the car connected.
  func tabBarTemplate(_ tabBarTemplate: CPTabBarTemplate, didSelect selectedTemplate: CPTemplate) {
    if tabBarTemplate === tabBar, let list = tabs["queue"], selectedTemplate === list {
      fill(list, "queue")
    }
  }

  private func loadingList() -> CPListTemplate {
    let list = CPListTemplate(title: "Minstrel", sections: [])
    list.emptyViewTitleVariants = ["Loading…"]
    return list
  }

  private func list(for node: CarNode) -> CPListTemplate {
    let list = CPListTemplate(title: node.title, sections: [])
    list.userInfo = node.id
    list.emptyViewTitleVariants = ["Loading…"]
    return list
  }

  private func fill(
    _ list: CPListTemplate, _ id: String, ready: @escaping (ArraySlice<CarNode>?) -> Void = { _ in }
  ) {
    bridge.nodes("children", id: id, limit: CPListTemplate.maximumItemCount) {
      [weak self, weak interface, weak list] nodes in
      guard let self, let list, let interface, self.interface === interface else { return ready(nil) }
      let shown = nodes.prefix(CPListTemplate.maximumItemCount)
      list.emptyViewTitleVariants = [id == "library" ? "No music servers found" : "Nothing here"]
      list.updateSections([CPListSection(items: shown.map(self.item))])
      ready(shown)
    }
  }

  private func item(_ node: CarNode) -> CPListItem {
    let item = CPListItem(text: node.title, detailText: node.subtitle)
    item.isPlaying = node.current
    if node.browsable { item.accessoryType = .disclosureIndicator }
    item.handler = { [weak self] _, completion in
      self?.select(node, completion) ?? completion()
    }
    if let url = node.art { loadImage(url, into: item) }
    return item
  }

  private func select(_ node: CarNode, _ completion: @escaping () -> Void) {
    guard let interface else { return completion() }
    if node.browsable {
      guard let parent = interface.topTemplate else { return completion() }
      let list = list(for: node)
      if interface.templates.count < Self.folderDepth {
        fill(list, node.id)
        push(list, from: parent, limit: Self.folderDepth, completion)
        return
      }
      // At the last folder level, keep CarPlay's row spinner until we know
      // whether this is another folder list or a list of tracks.
      fill(list, node.id) { [weak self, weak parent] shown in
        guard let self, let parent, let shown else { return completion() }
        let hasFolders = shown.contains(where: \.browsable)
        if hasFolders {
          // Keep the displaced list, including its own Back action. A track
          // list uses native Back so the album list stays exactly in place.
          list.backButton = CPBarButton(title: "Back") { [weak self, weak list] _ in
            guard let list else { return }
            self?.push(parent, from: list, limit: Self.folderDepth)
          }
        }
        self.push(list, from: parent, limit: hasFolders ? Self.folderDepth : Self.listDepth, completion)
      }
    } else if node.playable {
      bridge.call("play", ["id": node.id]) { [weak self, weak interface] _ in
        completion()
        guard let self, let interface, self.interface === interface else { return }
        self.showNowPlaying()
      }
    } else {
      completion()
    }
  }

  /// Shuffle and repeat on Now Playing, when offered. The car shows their
  /// state from the remote command center, which the app keeps up to date.
  private func showModes() {
    let buttons: [CPNowPlayingButton] = bridge.modes
      ? [
        CPNowPlayingShuffleButton { [weak self] _ in self?.bridge.call("shuffle") { _ in } },
        CPNowPlayingRepeatButton { [weak self] _ in self?.bridge.call("repeat") { _ in } },
      ]
      : []
    CPNowPlayingTemplate.shared.updateNowPlayingButtons(buttons)
  }

  func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
    guard interface?.topTemplate === nowPlayingTemplate, tabs["queue"] != nil else { return }
    // A tab template cannot also be on the navigation stack.
    let list = CPListTemplate(title: "Queue", sections: [])
    queueList = list
    fill(list, "queue")
    push(list, from: nowPlayingTemplate, limit: Self.listDepth)
  }

  private func showNowPlaying() {
    navigate { [weak self] done in
      guard let self, let interface = self.interface else { return done() }
      let playing = CPNowPlayingTemplate.shared
      if interface.topTemplate === playing { return done() }
      if interface.templates.contains(where: { $0 === playing }) {
        interface.pop(to: playing, animated: true) { _, _ in done() }
      } else {
        self.pushNow(playing, limit: Self.maxDepth, done)
      }
    }
  }

  /// CarPlay lets an audio app stack at most this many templates, the tab
  /// bar included, and ends the app when it goes deeper.
  private static let maxDepth = 5

  /// CarPlay can push Now Playing by itself. Leave room for it above
  /// tracks or Queue, and for tracks above any list of albums.
  private static let listDepth = maxDepth - 1
  private static let folderDepth = listDepth - 1

  /// Discard a late load or a second tap if the user has already moved on.
  private func push(
    _ template: CPTemplate, from source: CPTemplate, limit: Int,
    _ completion: @escaping () -> Void = {}
  ) {
    navigate { [weak self] done in
      guard let self, self.interface?.topTemplate === source else { done(); return completion() }
      self.pushNow(template, limit: limit) { done(); completion() }
    }
  }

  /// The push itself, run as one navigation step. The depth is read from
  /// `templates`, which counts a push only once it has finished; running one
  /// step at a time is what keeps that count true.
  private func pushNow(_ template: CPTemplate, limit: Int, _ done: @escaping () -> Void) {
    guard let interface else { return done() }
    let pushIt = { [weak self] in
      guard self?.interface === interface, interface.templates.count < limit else { return done() }
      interface.pushTemplate(template, animated: true) { _, _ in done() }
    }
    let templates = interface.templates
    if templates.count >= limit {
      interface.pop(to: templates[limit - 2], animated: false) { success, _ in
        if success { pushIt() } else { done() }
      }
    } else {
      pushIt()
    }
  }

  /// Pushes and pops finish asynchronously, and a second one started before
  /// the first has finished sees a stale depth: two pushes can both find room
  /// and together pass the limit, which ends the app. So navigation runs one
  /// step at a time; each step calls `done` when its transition has finished.
  private var navigating = false
  private var navigationGeneration = 0
  private var pendingNavigation: [(@escaping () -> Void) -> Void] = []

  private func navigate(_ step: @escaping (@escaping () -> Void) -> Void) {
    pendingNavigation.append(step)
    nextNavigation()
  }

  private func nextNavigation() {
    guard !navigating, !pendingNavigation.isEmpty else { return }
    navigating = true
    let step = pendingNavigation.removeFirst()
    let generation = navigationGeneration
    var finished = false
    step { [weak self] in
      guard let self, !finished, generation == self.navigationGeneration else { return }
      finished = true
      self.navigating = false
      self.nextNavigation()
    }
  }

  private func loadImage(_ url: URL, into item: CPListItem) {
    if let image = images.object(forKey: url as NSURL) {
      item.setImage(image)
      return
    }
    guard let session else { return }
    pending[url, default: []].append(item)
    guard pending[url]?.count == 1 else { return }
    let size = CPListItem.maximumImageSize
    session.dataTask(with: url) { [weak self, weak session] data, _, _ in
      let scaled = data.flatMap { UIImage(data: $0) }.map { Self.scaled($0, to: size) }
      DispatchQueue.main.async {
        guard let self, let session, self.session === session,
              let items = self.pending.removeValue(forKey: url), let scaled else { return }
        self.images.setObject(scaled, forKey: url as NSURL)
        for item in items { item.setImage(scaled) }
      }
    }.resume()
  }

  /// Album art can be large; the car shows a thumbnail.
  private static func scaled(_ image: UIImage, to size: CGSize) -> UIImage {
    let factor = min(size.width / image.size.width, size.height / image.size.height, 1)
    let target = CGSize(width: image.size.width * factor, height: image.size.height * factor)
    return UIGraphicsImageRenderer(size: target).image { _ in
      image.draw(in: CGRect(origin: .zero, size: target))
    }
  }
}
