import CarPlay
import UIKit

/// The CarPlay screen: Recent, Library and Queue over the Dart car library,
/// which keeps it to audio. Playback itself is the app's usual Now Playing.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate,
  CPNowPlayingTemplateObserver, CPTabBarTemplateDelegate,
  CPInterfaceControllerDelegate, CPSessionConfigurationDelegate {
  private let bridge = CarPlayBridge.shared
  private var interface: CPInterfaceController?
  private var tabBar: CPTabBarTemplate?
  /// The tab lists, by node id, so they can be refreshed in place.
  private var tabs: [String: CPListTemplate] = [:]
  private weak var queueList: CPListTemplate?
  private let images = NSCache<NSURL, UIImage>()
  private var pending: [URL: [CPListItem]] = [:]
  private var session: URLSession?
  private var configuration: CPSessionConfiguration?

  func templateApplicationScene(
    _ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController
  ) {
    interface = interfaceController
    interfaceController.delegate = self
    configuration = CPSessionConfiguration(delegate: self)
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
    let tabBar = CPTabBarTemplate(templates: [loadingList("Minstrel")])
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
    configuration = nil
    interfaceController.delegate = nil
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
      if let interface, id.hasPrefix("c|") || id.hasPrefix("r|") {
        for template in interface.templates {
          var current = template.userInfo as? FolderScreen
          while let screen = current {
            if screen.directory.node.id == id { screen.stale = true }
            current = screen.displaced?.userInfo as? FolderScreen
          }
        }
        if let top = interface.topTemplate { refreshFolder(top) }
      }
    }
  }

  private func loadTabs() {
    bridge.nodes("roots") { [weak self, weak tabBar] roots in
      guard let self, let tabBar, self.tabBar === tabBar, !roots.isEmpty else { return }
      var tabs: [String: CPListTemplate] = [:]
      let templates = roots.map { root -> CPListTemplate in
        let list = self.tabs[root.id] ?? self.loadingList(root.title)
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

  private func loadingList(_ title: String) -> CPListTemplate {
    let list = CPListTemplate(title: title, sections: [])
    list.emptyViewTitleVariants = ["Loading…"]
    return list
  }

  private func fill(_ list: CPListTemplate, _ id: String) {
    bridge.nodes("children", id: id, limit: CPListTemplate.maximumItemCount) {
      [weak self, weak interface, weak list] nodes in
      guard let self, let list, let interface, self.interface === interface else { return }
      let shown = nodes.prefix(CPListTemplate.maximumItemCount)
      list.emptyViewTitleVariants = [id == "library" ? "No music servers found" : "Nothing here"]
      list.updateSections([CPListSection(items: shown.map(self.item))])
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
      open(node, from: parent, completion)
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

  /// All views of one folder share a single set of artwork sources in Dart.
  private final class FolderArtwork {
    let key = UUID().uuidString

    deinit {
      DispatchQueue.main.async { [key] in
        CarPlayBridge.shared.call("closeFolder", ["folder": key]) { _ in }
      }
    }
  }

  /// Filters replace one stack entry. Only keep a parent template if
  /// opening another folder displaced it at CarPlay's depth limit.
  private final class FolderScreen {
    let directory: CarPlayDirectory
    let limits: CarPlayLimits
    let artwork: FolderArtwork
    let displaced: CPTemplate?
    var stale = false

    init(_ directory: CarPlayDirectory, _ limits: CarPlayLimits, _ displaced: CPTemplate?, _ artwork: FolderArtwork) {
      self.artwork = artwork
      self.directory = directory
      self.limits = limits
      self.displaced = displaced
    }
  }

  private var limits: CarPlayLimits { CarPlayLimits(maximum: CPListTemplate.maximumItemCount) }

  private func open(
    _ node: CarNode, from source: CPTemplate, replacing: FolderScreen? = nil,
    _ completion: @escaping () -> Void = {}
  ) {
    let artwork = FolderArtwork()
    bridge.nodes("children", id: node.id, folder: artwork.key) { [weak self, weak source] rows in
      guard let self, let source, let interface = self.interface,
            interface.topTemplate === source else { return completion() }
      let directory = CarPlayDirectory(node: node, rows: rows)
      let depth = directory.hasFolders ? Self.folderDepth : Self.listDepth
      let displaced = replacing == nil && interface.templates.count >= depth ? source : replacing?.displaced
      let template = self.folderTemplate(directory, displaced: displaced, artwork: artwork)
      let limit = replacing == nil ? depth : interface.templates.count
      self.push(template, from: source, limit: limit, completion)
    }
  }

  private func replace(_ screen: FolderScreen, with directory: CarPlayDirectory) {
    guard let interface, let source = interface.topTemplate, !screen.stale,
          source.userInfo as? FolderScreen === screen else { return }
    let template = folderTemplate(directory, displaced: screen.displaced, artwork: screen.artwork)
    push(template, from: source, limit: interface.templates.count)
  }

  private func folderTemplate(
    _ directory: CarPlayDirectory, displaced: CPTemplate?, artwork: FolderArtwork
  ) -> CPTemplate {
    let limits = self.limits
    let screen = FolderScreen(directory, limits, displaced, artwork)
    let change: (CarPlayDirectory.Action) -> Void = { [weak self] action in
      self?.replace(screen, with: directory.applying(action))
    }
    let groups = directory.groups(limits, slots: CPGridTemplateMaximumItems)
    let template: CPTemplate & CPBarButtonProviding
    if groups.isEmpty {
      let title = directory.offersFilter(limits) || directory.filtered ? directory.title : directory.node.title
      let items = directory.rows.map(item)
      let list = CPListTemplate(title: title, sections: [CPListSection(items: items)])
      let ids = directory.rows.map(\.id)
      bridge.call("artwork", ["folder": artwork.key, "ids": ids]) { [weak self, weak list, weak interface] result in
        guard let self, list != nil, let interface, self.interface === interface,
              let urls = result as? [String: String] else { return }
        for (id, item) in zip(ids, items) {
          if let url = urls[id].flatMap(URL.init(string:)) { self.loadImage(url, into: item) }
        }
      }
      list.emptyViewTitleVariants = ["Nothing here"]
      if directory.showingList {
        list.leadingNavigationBarButtons = [CPBarButton(title: "A–Z") { _ in change(.back) }]
      }
      template = list
    } else {
      let buttons = groups.map { group in
        // Cyrillic А–С looks like Latin A–C; say which alphabet it is.
        let count = "\(group.rows.count)"
        let titles = group.script.map { ["\($0) · \(count)", count] } ?? [count]
        let button = CPGridButton(titleVariants: titles, image: tile(group.label)) { _ in
          change(.select(group))
        }
        button.accessibilityLabel = "\(group.name), \(group.rows.count)"
        return button
      }
      let grid = CPGridTemplate(title: directory.title, gridButtons: buttons)
      let show = CPBarButton(title: "Show list (\(directory.rows.count))") { _ in change(.list) }
      show.isEnabled = directory.rows.count <= limits.maximum
      grid.leadingNavigationBarButtons = [show]
      template = grid
    }

    var buttons: [CPBarButton] = []
    if directory.offersFilter(limits) {
      let limit = CPBarButton(title: "Limit \(limits.selected)") { [weak self] _ in self?.chooseLimit(screen) }
      limit.isEnabled = limits.options.count > 1
      buttons.append(limit)
    }
    if directory.filtered || directory.showingList {
      buttons.append(CPBarButton(title: "Reset") { _ in change(.reset) })
      template.backButton = CPBarButton(title: "Back") { _ in change(.back) }
    } else if let displaced {
      template.backButton = CPBarButton(title: "Back") { [weak self, weak template] _ in
        guard let template else { return }
        self?.push(displaced, from: template, limit: Self.folderDepth)
      }
    }
    template.trailingNavigationBarButtons = buttons
    template.userInfo = screen
    return template
  }

  private func chooseLimit(_ screen: FolderScreen) {
    guard let interface, let source = interface.topTemplate, interface.presentedTemplate == nil,
          source.userInfo as? FolderScreen === screen else { return }
    let limits = self.limits
    let title = "List limit · Max \(limits.options.last!)"
    let choose: (Int) -> Void = { [weak self, weak interface, weak source] choice in
      guard let self, let interface, let source, self.interface === interface,
            interface.topTemplate === source else { return }
      self.limits.save(choice)
      self.refreshFolder(source)
    }
    if #available(iOS 17.0, *) {
      var actions = limits.options.map { value in
        let label = value == limits.selected ? "✓ \(value)" : "\(value)"
        return CPAlertAction(title: label, style: .default) { _ in choose(value) }
      }
      actions.append(CPAlertAction(title: "Cancel", style: .cancel) { _ in })
      let sheet = CPActionSheetTemplate(title: title, message: nil, actions: actions)
      interface.presentTemplate(sheet, animated: true, completion: nil)
    } else {
      // Audio apps can only present action sheets from iOS 17 onwards.
      let picker = CPGridTemplate(title: title, gridButtons: [])
      let buttons = limits.options.map { value in
        let label = value == limits.selected ? "Selected" : "\(value)"
        return CPGridButton(titleVariants: [label], image: tile("\(value)")) { [weak self, weak picker] _ in
          self?.navigate { [weak interface] done in
            guard let interface, let picker, interface.topTemplate === picker else { return done() }
            interface.popTemplate(animated: true) { success, _ in
              done()
              if success { choose(value) }
            }
          }
        }
      }
      picker.updateGridButtons(buttons)
      push(picker, from: source, limit: Self.listDepth)
    }
  }

  private func tile(_ label: String) -> UIImage {
    let size = CGSize(width: 96, height: 96)
    let format = UIGraphicsImageRendererFormat()
    format.scale = interface?.carTraitCollection.displayScale ?? 2
    return UIGraphicsImageRenderer(size: size, format: format).image { context in
      // Keep the distinguishing letters large for long shared prefixes.
      let lines = label.components(separatedBy: "–").map { part in
        part.count > 6 && Int(part) == nil ? "…\(part.suffix(4))" : part
      }
      let paragraph = NSMutableParagraphStyle()
      paragraph.alignment = .center
      let text = NSAttributedString(string: lines.joined(separator: label.count > 5 ? "–\n" : "–"), attributes: [
        .font: UIFont.boldSystemFont(ofSize: 36), .foregroundColor: UIColor.white, .paragraphStyle: paragraph,
      ])
      UIColor.systemIndigo.setFill()
      UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 18).fill()
      let bounds = text.size()
      let scale = min(1, 90 / max(1, bounds.width, bounds.height))
      context.cgContext.translateBy(x: size.width / 2, y: size.height / 2)
      context.cgContext.scaleBy(x: scale, y: scale)
      text.draw(at: CGPoint(x: -bounds.width / 2, y: -bounds.height / 2))
    }.withRenderingMode(.alwaysOriginal)
  }

  func sessionConfiguration(
    _ sessionConfiguration: CPSessionConfiguration, limitedUserInterfacesChanged interfaces: CPLimitableUserInterface
  ) {
    guard sessionConfiguration === configuration, let top = interface?.topTemplate else { return }
    refreshFolder(top)
  }

  func templateDidAppear(_ aTemplate: CPTemplate, animated: Bool) {
    if !navigating { refreshFolder(aTemplate) }
  }

  private func refreshFolder(_ template: CPTemplate) {
    guard interface?.topTemplate === template, let screen = template.userInfo as? FolderScreen else { return }
    if screen.stale {
      open(screen.directory.node, from: template, replacing: screen)
    } else if screen.limits != limits, screen.limits.maximum != limits.maximum
                || screen.directory.offersFilter(screen.limits) || screen.directory.offersFilter(limits) {
      // The car's own cap can hide rows, so a change to it always rebuilds.
      // A short menu, such as a server's top level, looks the same at any
      // chosen limit: rebuilding it for that would only cost a pop and a push.
      let directory = screen.directory
      replace(screen, with: directory.showingList ? directory.applying(.back) : directory)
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
      interface.pushTemplate(template, animated: true) { [weak self] success, _ in
        done()
        if success { self?.refreshFolder(template) }
      }
    }
    let templates = interface.templates
    if templates.count >= limit {
      // CarPlay refuses popToTemplate: for the root (the tab bar), which is
      // where replacing a folder right above it has to go.
      let popped: (Bool, Error?) -> Void = { success, _ in
        if success { pushIt() } else { done() }
      }
      if limit - 2 <= 0 {
        interface.popToRootTemplate(animated: false, completion: popped)
      } else {
        interface.pop(to: templates[limit - 2], animated: false, completion: popped)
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
