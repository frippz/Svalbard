import SwiftUI

/// What the user decides on before a restore from an archive class: how much
/// it is, how long it can take and what it costs. Nothing is requested from
/// S3 before they accept: docs/backup-runner.md#restoring-from-glacier.
@MainActor @Observable
final class ArchiveRestoreOffer: Identifiable {
    let items: [SnapshotItem]
    let place: SnapshotBrowser.Place
    /// Where the user chose to restore to.
    let parent: URL
    private(set) var size = SnapshotBrowser.Loading<UInt64>.loading
    var tier = RetrievalTier.standard

    private let region: String?
    private let readSize: () async throws -> UInt64

    init(_ items: [SnapshotItem], at place: SnapshotBrowser.Place, to parent: URL, from backupSet: BackupSet, at destination: Destination, reader: SnapshotReader) {
        self.items = items
        self.place = place
        self.parent = parent
        region = if case .s3(let region, _, _) = destination.kind { region } else { nil }
        readSize = {
            try await reader.size(of: items.map(\.name), in: place.folder, of: place.snapshot, in: backupSet, at: destination)
        }
    }

    func loadSize() async {
        size = .loading
        do { size = .loaded(try await readSize()) } catch {
            if !Task.isCancelled { size = .failed(error.localizedDescription) }
        }
    }

    var bytes: UInt64? {
        if case .loaded(let bytes) = size { bytes } else { nil }
    }

    /// `nil` while the size is not known.
    var costText: String? {
        guard let bytes else { return nil }
        guard let cost = region.flatMap({ RetrievalPrices.estimate(bytes: bytes, tier: tier, region: $0) }) else {
            return "No estimate available"
        }
        func dollars(_ amount: Double) -> String { amount.formatted(.currency(code: "USD").presentation(.isoCode)) }
        return cost < 0.01 ? "Less than \(dollars(0.01))" : "About \(dollars(cost))"
    }

    var costNote: String {
        guard let region, RetrievalPrices.byRegion[region] != nil else {
            return "Svalbard does not know the prices of this region. Amazon still charges for the retrieval, its requests and the download."
        }
        return "An estimate before tax, with Amazon’s prices from \(RetrievalPrices.published), for the retrieval, its requests and the download. Whole packs of about 16 MiB are retrieved, so the real amount can be higher."
    }
}

struct ArchiveRestoreSheet: View {
    @Bindable var offer: ArchiveRestoreOffer
    let restore: (RetrievalTier) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent("Items", value: Restore.title(offer.items.map(\.name)))
                    LabeledContent("Restore to", value: (offer.parent.path as NSString).abbreviatingWithTildeInPath)
                    LabeledContent("Size") { size }
                } header: {
                    Text("Restore from Glacier Deep Archive")
                } footer: {
                    Text("Amazon S3 must bring these files back from the archive before Svalbard can restore them.")
                }
                Section {
                    Picker("Speed", selection: $offer.tier) {
                        ForEach(RetrievalTier.allCases) { tier in
                            Text("\(tier.rawValue), up to \(tier.longestWaitHours) hours").tag(tier)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .accessibilityIdentifier("retrievalTier")
                    LabeledContent("Longest wait", value: "\(offer.tier.longestWaitHours) hours, then the download")
                    LabeledContent("Estimated cost", value: offer.costText ?? "--")
                } footer: {
                    Text(offer.costNote)
                }
                Section {
                } footer: {
                    Text("The Mac may sleep while it waits, and Svalbard may be closed. Don’t change the files in the new folder until the restore is done.")
                }
            }
            .formStyle(.grouped)
            HStack {
                Text("Nothing is requested or billed until you choose Restore.").foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Restore") {
                    dismiss()
                    restore(offer.tier)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(offer.bytes == nil)
                .accessibilityIdentifier("acceptArchiveRestore")
            }
            .padding()
        }
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .task { await offer.loadSize() }
    }

    @ViewBuilder private var size: some View {
        switch offer.size {
        case .loading:
            ProgressView().controlSize(.small).accessibilityLabel("Reading the size")
        case .loaded(let bytes):
            Text(Int64(clamping: bytes).formatted(.byteCount(style: .file)))
        case .failed(let reason):
            VStack(alignment: .trailing) {
                Label("The size could not be read. \(reason)", systemImage: "exclamationmark.triangle").textSelection(.enabled)
                Button("Try Again") { Task { await offer.loadSize() } }
            }
        }
    }
}
