import SwiftUI
import UIKit

/// What plays next, named as on Apple Podcasts: Queue holds the episodes you chose with Play
/// Next and Add to Queue, which play first, and Continue Playing what the show or playlist
/// plays after them. Now Playing shows it in place of the artwork, above its controls.
struct QueueList: View {
  @Environment(PodvelinModel.self) private var model

  var body: some View {
    let manual = model.playback.queue.queuedItems
    let next = model.playback.queue.continuation

    if manual.isEmpty && next.isEmpty {
      List {
        ContentUnavailableView(
          "Queue Is Empty", systemImage: "list.bullet",
          description: Text("Add episodes using Play Next or Add to Queue.")
        )
        .listRowBackground(Color.clear)
      }
      .listStyle(.plain)
      .scrollContentBackground(.hidden)
      .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    } else {
      QueueCollection(model: model, manual: manual, next: next)
    }
  }
}

/// The queue as a UIKit list. As on Apple Podcasts, its reorder handles show as soon as it
/// opens and a swipe still offers Remove, which a SwiftUI list can't do at once: it shows the
/// handles only while editing, which turns its swipe actions off.
private struct QueueCollection: UIViewRepresentable {
  let model: PodvelinModel
  let manual: [PlaybackQueueItem]
  let next: [PlaybackReference]

  func makeCoordinator() -> Coordinator { Coordinator(model: model) }

  func makeUIView(context: Context) -> UICollectionView { context.coordinator.makeView() }

  func updateUIView(_ view: UICollectionView, context: Context) {
    context.coordinator.show(manual: manual, next: next)
  }

  @MainActor final class Coordinator: NSObject, UICollectionViewDelegate {
    private enum Section { case queue, continuing }
    private enum Row: Hashable {
      case queued(id: String)
      case continuing(PlaybackReference)
    }

    private let model: PodvelinModel
    private var dataSource: UICollectionViewDiffableDataSource<Section, Row>?
    /// The queued episodes the rows show, by their identifiers.
    private var queued: [String: PlaybackQueueItem] = [:]

    init(model: PodvelinModel) { self.model = model }

    func makeView() -> UICollectionView {
      var list = UICollectionLayoutListConfiguration(appearance: .plain)
      list.backgroundColor = .clear
      list.headerMode = .supplementary
      list.trailingSwipeActionsConfigurationProvider = { [weak self] in self?.removeAction(at: $0) }
      let layout = UICollectionViewCompositionalLayout { [list] _, environment in
        let section = NSCollectionLayoutSection.list(using: list, layoutEnvironment: environment)
        // The player shows through the list, so a heading pinned at the top would sit over the
        // rows passing under it. It scrolls with them instead.
        for heading in section.boundarySupplementaryItems { heading.pinToVisibleBounds = false }
        return section
      }
      let view = UICollectionView(frame: .zero, collectionViewLayout: layout)
      view.backgroundColor = .clear
      view.allowsSelection = false
      view.delegate = self
      // Larger, a section heading alone fills the room the player's controls leave it.
      view.maximumContentSizeCategory = .accessibilityMedium

      let model = model
      let cell = UICollectionView.CellRegistration<UICollectionViewListCell, Row> {
        [weak self] cell, _, row in
        cell.backgroundConfiguration = .clear()
        switch row {
        case .queued(let id):
          guard let item = self?.queued[id] else { return }
          cell.contentConfiguration = UIHostingConfiguration {
            QueueRow(item: item).environment(model)
          }
          cell.accessories = [.reorder(displayed: .always)]
        case .continuing(let reference):
          cell.contentConfiguration = UIHostingConfiguration {
            ContinuationRow(reference: reference).environment(model)
          }
          cell.accessories = []
        }
      }
      let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
        elementKind: UICollectionView.elementKindSectionHeader
      ) { [weak self] header, _, indexPath in
        let queue = self?.dataSource?.sectionIdentifier(for: indexPath.section) == .queue
        header.backgroundConfiguration = .clear()
        header.contentConfiguration = UIHostingConfiguration {
          QueueHeading(title: queue ? "Queue" : "Continue Playing", clears: queue)
            .environment(model)
        }
      }

      let dataSource = UICollectionViewDiffableDataSource<Section, Row>(collectionView: view) {
        view, indexPath, row in
        view.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: row)
      }
      dataSource.supplementaryViewProvider = { view, _, indexPath in
        view.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
      }
      dataSource.reorderingHandlers.canReorderItem = { row in
        if case .queued = row { true } else { false }
      }
      dataSource.reorderingHandlers.didReorder = { [weak self] transaction in
        let order = transaction.finalSnapshot.itemIdentifiers(inSection: .queue).compactMap {
          if case .queued(let id) = $0 { id } else { nil }
        }
        self?.reorderQueue(to: order)
      }
      self.dataSource = dataSource
      return view
    }

    func show(manual: [PlaybackQueueItem], next: [PlaybackReference]) {
      guard let dataSource else { return }
      queued = Dictionary(manual.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      var snapshot = NSDiffableDataSourceSnapshot<Section, Row>()
      if !manual.isEmpty {
        snapshot.appendSections([.queue])
        snapshot.appendItems(manual.map { .queued(id: $0.id) }, toSection: .queue)
      }
      if !next.isEmpty {
        snapshot.appendSections([.continuing])
        snapshot.appendItems(next.map(Row.continuing), toSection: .continuing)
      }
      let current = dataSource.snapshot()
      guard snapshot.sectionIdentifiers != current.sectionIdentifiers
        || snapshot.itemIdentifiers != current.itemIdentifiers
      else { return }
      dataSource.apply(snapshot, animatingDifferences: current.numberOfItems > 0)
    }

    /// Moves the queued episodes into the order a drag left them in.
    private func reorderQueue(to order: [String]) {
      var current = model.playback.queue.queuedItems.map(\.id)
      for (offset, id) in order.enumerated() {
        guard let index = current.firstIndex(of: id), index != offset else { continue }
        model.playback.moveQueueItems(fromOffsets: [index], toOffset: offset)
        current.move(fromOffsets: [index], toOffset: offset)
      }
    }

    private func removeAction(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
      guard case .queued(let id) = dataSource?.itemIdentifier(for: indexPath) else { return nil }
      let remove = UIContextualAction(style: .destructive, title: String(localized: "Remove")) {
        [weak self] _, _, done in
        self?.model.playback.removeQueueItem(id)
        done(true)
      }
      return UISwipeActionsConfiguration(actions: [remove])
    }

    /// Queued episodes stay in the queue, above Continue Playing.
    func collectionView(
      _ view: UICollectionView,
      targetIndexPathForMoveOfItemFromOriginalIndexPath original: IndexPath,
      atCurrentIndexPath current: IndexPath, toProposedIndexPath proposed: IndexPath
    ) -> IndexPath {
      guard proposed.section != original.section else { return proposed }
      let last = view.numberOfItems(inSection: original.section) - 1
      return IndexPath(
        item: proposed.section > original.section ? last : 0, section: original.section)
    }
  }
}

/// A section heading in the queue, with Clear beside Queue's.
private struct QueueHeading: View {
  @Environment(PodvelinModel.self) private var model
  let title: LocalizedStringKey
  let clears: Bool

  var body: some View {
    HStack(spacing: 8) {
      Text(title)
        .accessibilityAddTraits(.isHeader)
      Spacer()
      if clears {
        Button("Clear", action: model.playback.clearQueue)
          .accessibilityLabel("Clear Queue")
          .buttonStyle(HeaderButtonStyle())
      }
    }
    .font(.headline)
  }
}

/// A text button in a section heading, with the 44-point hit region Apple's guidelines give a
/// button, and room between its neighbor's text and its own.
private struct HeaderButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .foregroundStyle(.tint)
      .opacity(configuration.isPressed ? 0.4 : 1)
      .padding(.horizontal, 8)
      .frame(minWidth: 44, minHeight: 44)
      .contentShape(.rect)
  }
}

private struct ContinuationRow: View {
  @Environment(PodvelinModel.self) private var model
  let reference: PlaybackReference

  var body: some View {
    // Always one row, so the list doesn't read every episode to count its rows.
    VStack(spacing: 0) {
      if let item = model.playback.queue.item(for: reference) { QueueRow(item: item) }
    }
  }
}

private struct QueueRow: View {
  @Environment(PodvelinModel.self) private var model
  let item: PlaybackQueueItem

  var body: some View {
    Button {
      model.play(.queued(item))
    } label: {
      HStack(spacing: 12) {
        PodcastArtwork(
          url: item.entry.episode.effectiveArtworkURL, title: item.entry.episode.showTitle, size: 40,
          corner: 8)
        VStack(alignment: .leading, spacing: 3) {
          Text(item.entry.episode.title).font(.subheadline.weight(.semibold))
          Text(item.entry.episode.showTitle).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityHint("Plays this queue item")
  }
}

struct GainScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Form {
        Section {
          GainSlider(
            value: Binding(get: { model.playback.gain }, set: model.playback.setGain)
          )
          .disabled(!model.playback.isGainAvailable)
          Button("Reset to 0 dB") { model.playback.setGain(0) }
            .disabled(!model.playback.isGainAvailable || model.playback.gain == 0)
        } header: {
          Text("Episode Gain")
        } footer: {
          Text(
            model.playback.gainLimitation
              ?? String(
                localized: "Adjusts the episode’s audio level independently of system volume."))
        }

        if let episode = model.playback.currentEpisode {
          Section(episode.showTitle) {
            Button("Save Gain for This Show") { model.playback.saveGainForCurrentShow() }
              .disabled(!model.playback.isGainAvailable)
            if model.playback.hasShowGainOverride {
              Button("Use Default Gain") { model.playback.clearGainForCurrentShow() }
            }
          }
        }
      }
      .navigationTitle("Gain")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
    .presentationDetents([.medium, .large])
  }
}

struct GainSlider: View {
  @Binding var value: Double
  var onEditingChanged: (Bool) -> Void = { _ in }

  var body: some View {
    let formatted = PodvelinStyle.gain(value)
    VStack(alignment: .leading, spacing: 8) {
      LabeledContent("Gain") {
        Text(formatted).font(.body.monospacedDigit())
      }
      Slider(
        value: $value, in: PlaybackController.gainRange, step: 0.5,
        onEditingChanged: onEditingChanged
      )
      .accessibilityLabel("Audio gain")
      .accessibilityValue(formatted)
    }
  }
}
