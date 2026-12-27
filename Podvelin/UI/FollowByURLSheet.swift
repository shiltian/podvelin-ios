import SwiftUI

/// Follows a show from its feed's address, for Library's Follow a Show by URL, then opens its
/// page.
struct FollowByURLSheet: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @FocusState private var editing: Bool
  @State private var address = ""
  @State private var loading = false
  @State private var error: String?
  @State private var request: Task<Void, Never>?
  @Environment(\.navigate) private var navigate

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("https://example.com/podcast.xml", text: $address)
            .focused($editing)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.go)
            .onSubmit(submit)
            .accessibilityLabel("Podcast feed URL")
        } header: {
          Text("RSS URL")
        } footer: {
          Text("Enter the publisher’s public HTTPS podcast feed.")
        }
        if loading {
          ProgressView("Reading Feed")
        }
        if let error {
          Label(error, systemImage: "exclamationmark.circle")
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle("Follow a Show by URL")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel) { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Follow", action: submit)
            .disabled(loading || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
    }
    .onAppear { editing = true }
    .presentationSizing(.form)
    .onDisappear { request?.cancel() }
  }

  private func submit() {
    guard !loading else { return }
    let entered = address.trimmingCharacters(in: .whitespacesAndNewlines)
    let urlString = entered.contains("://") ? entered : "https://" + entered
    guard let url = PodcastURL.https(urlString, upgradingHTTP: false) else {
      error = String(localized: "Enter a valid public HTTPS feed URL.")
      return
    }
    loading = true
    error = nil
    request = Task {
      defer { loading = false }
      do {
        let show = try await model.openFeed(at: url)
        try Task.checkCancellation()
        if !show.isFollowed { model.perform { try model.library.toggleFollow(show) } }
        dismiss()
        navigate(.show(show.metadata))
      } catch  where !Task.isCancelled {
        self.error = error.localizedDescription
      } catch {}
    }
  }
}
