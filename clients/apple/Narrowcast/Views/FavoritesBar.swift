import SwiftUI
import NarrowcastProtocol

// Horizontal scrolling bar of saved presets above the freq display. One tap
// applies freq + mode + squelch + gain. Long press opens a context menu to
// overwrite the entry with what the radio is doing now, or remove it. Plus
// button captures the current state into a new entry.
struct FavoritesBar: View {
    @EnvironmentObject var store: FavoritesStore
    @ObservedObject var vm: ConnectionViewModel

    @State private var showAdd = false
    // The favourite a confirm dialog is currently asking about. Overwriting a
    // saved preset is one long press away from a mis-tap, and the entry it
    // replaces is not recoverable, so the change is shown before it is made.
    @State private var pendingUpdate: Favorite?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(store.favorites) { fav in
                    chip(for: fav)
                }
                if store.favorites.isEmpty {
                    emptyHint
                }
                addChip
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }
        .frame(maxWidth: .infinity)
        .sheet(isPresented: $showAdd) {
            AddFavoriteSheet(vm: vm)
                .presentationDetents([.medium])
        }
        .alert(updateAlertTitle, isPresented: updateAlertShown, presenting: pendingUpdate) { fav in
            Button("Cancel", role: .cancel) {}
            Button("Update") {
                store.update(fav.replacingParameters(from: liveSnapshot(named: fav.name)))
            }
        } message: { fav in
            Text(changeSummary(for: fav))
        }
    }

    /// The live radio state, as a Favorite, under the given name. The name is
    /// only along for the ride — an update keeps the entry's own.
    private func liveSnapshot(named name: String) -> Favorite {
        vm.currentSnapshotForFavorite(name: name)
    }

    private func changes(for fav: Favorite) -> [Favorite.FieldChange] {
        guard vm.freqHz != 0 else { return [] }
        return fav.changes(to: liveSnapshot(named: fav.name))
    }

    private func changeSummary(for fav: Favorite) -> String {
        changes(for: fav)
            .map { "\($0.label)  \($0.before) → \($0.after)" }
            .joined(separator: "\n")
    }

    private var updateAlertTitle: Text {
        Text(pendingUpdate.map { "Update “\($0.name)”?" } ?? "")
    }

    private var updateAlertShown: Binding<Bool> {
        Binding(get: { pendingUpdate != nil }, set: { if !$0 { pendingUpdate = nil } })
    }

    private func chip(for fav: Favorite) -> some View {
        Button {
            vm.applyFavorite(fav)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(fav.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                HStack(spacing: 6) {
                    Text(String(format: "%.3f MHz", fav.freqMHz))
                        .monospacedDigit()
                    Text("•").foregroundStyle(.tertiary)
                    Text(fav.mode.label)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minWidth: 130, alignment: .leading)
            .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .contextMenu {
            // Disabled rather than hidden when nothing differs: the greyed
            // row answers "why is this doing nothing" without the user
            // having to guess.
            Button {
                pendingUpdate = fav
            } label: {
                Label("Update to Current", systemImage: "arrow.clockwise")
            }
            .disabled(changes(for: fav).isEmpty)

            Button(role: .destructive) {
                store.remove(id: fav.id)
            } label: {
                Label("Remove", systemImage: "trash")
            }
        }
    }

    private var emptyHint: some View {
        Text("Tap + to save the current freq")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
    }

    private var addChip: some View {
        Button {
            showAdd = true
        } label: {
            Image(systemName: "plus")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.tint)
                .frame(width: 44, height: 44)
                .background(Color(.tertiarySystemFill), in: .circle)
        }
        .buttonStyle(.plain)
        .disabled(vm.freqHz == 0)
    }
}

struct AddFavoriteSheet: View {
    @ObservedObject var vm: ConnectionViewModel
    @EnvironmentObject var store: FavoritesStore
    @Environment(\.dismiss) var dismiss
    @State private var name: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField(autoName, text: $name)
                }
                Section("Snapshot") {
                    LabeledContent("Frequency", value: String(format: "%.3f MHz", Double(vm.freqHz) / 1_000_000))
                    LabeledContent("Mode", value: vm.mode.label)
                    // One decimal, as the squelch readout and the update
                    // dialog both show it. Rounding to Int here made a
                    // calibrated -62.4 read as -62 in the entry it created.
                    LabeledContent("Squelch", value: String(format: "%.1f dB", vm.squelchDb))
                    LabeledContent("Gain", value: vm.autoGain ? "auto" : "\(Int(vm.manualGainDb)) dB")
                }
            }
            .navigationTitle("New Favorite")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Save") {
                        let n = name.trimmingCharacters(in: .whitespaces)
                        let fav = vm.currentSnapshotForFavorite(name: n.isEmpty ? autoName : n)
                        store.add(fav)
                        dismiss()
                    }
                }
            }
        }
    }

    private var autoName: String {
        String(format: "%.3f %@", Double(vm.freqHz) / 1_000_000, vm.mode.label)
    }
}
