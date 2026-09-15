//
//  ClipboardHistoryView.swift
//  DropNest
//
//  Created on 2026-08-07.
//  Notch tab: browse / search clipboard history, click to copy back.
//

import SwiftUI

struct ClipboardHistoryView: View {
    @StateObject private var store = ClipboardHistoryStore.shared
    @StateObject private var cvm = ClipboardHistoryViewModel.shared
    @StateObject private var quickLookService = QuickLookService()
    @State private var confirmClear: Bool = false
    @State private var confirmResetTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 6) {
            if !store.items.isEmpty {
                searchBar
            }
            content
        }
        .quickLookPresenter(using: quickLookService)
        .onAppear {
            cvm.refreshDisplayedItems(from: store.items)
        }
        .onReceive(store.$items) { _ in
            // `store.$items` emits during willSet, before the new array is set.
            // Hop to the next runloop turn so `store.items` reflects the mutated
            // array when refreshing. Search-text changes are handled synchronously
            // via `searchText.didSet`, so this only covers store mutations.
            Task { @MainActor in
                cvm.refreshDisplayedItems(from: store.items)
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("Search Clipboard History", text: $cvm.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(.callout, design: .rounded))
                if !cvm.searchText.isEmpty {
                    Button {
                        cvm.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            // Clear button lives OUTSIDE the search field capsule.
            clearButton
        }
        .padding(.horizontal, 12)
    }

    /// Two-step clear: first tap arms ("Confirm Clear?"), second tap executes.
    /// Avoids system alert sheets that may not present reliably on the
    /// non-activating notch panel.
    private var clearButton: some View {
        Button(role: .destructive) {
            if confirmClear {
                confirmResetTask?.cancel()
                confirmClear = false
                store.clearAll()
            } else {
                confirmClear = true
                confirmResetTask?.cancel()
                confirmResetTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled else { return }
                    confirmClear = false
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: confirmClear ? "exclamationmark.triangle.fill" : "trash")
                    .font(.system(size: 11))
                if confirmClear {
                    Text("Confirm Clear?")
                        .font(.system(.caption2, design: .rounded))
                        .fontWeight(.semibold)
                }
            }
            .foregroundStyle(confirmClear ? .red : .red.opacity(0.85))
        }
        .buttonStyle(.plain)
        .help(String(localized: "Clear all clipboard history", locale: LanguageManager.shared.currentLocale))
        .animation(.smooth(duration: 0.15), value: confirmClear)
    }

    @ViewBuilder
    private var content: some View {
        let displayed = cvm.cachedDisplayedItems
        if store.items.isEmpty {
            emptyState(icon: "clipboard", text: "No Clipboard History", hint: "Copied text, images, and files will appear here")
        } else if displayed.isEmpty {
            emptyState(icon: "magnifyingglass", text: "No Matching Records", hint: "Try a different keyword")
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(displayed) { item in
                        ClipboardItemView(item: item) {
                            cvm.copyBack(item)
                        }
                        .contextMenu {
                            if item.isPinned {
                                Button("Unpin") {
                                    store.togglePin(item)
                                }
                            } else {
                                Button("Pin") {
                                    store.togglePin(item)
                                }
                            }
                            let qlURLs = cvm.quickLookURLs(for: item)
                            if !qlURLs.isEmpty {
                                Button("Quick Look") {
                                    quickLookService.show(urls: qlURLs)
                                }
                            }
                            Divider()
                            Button("Delete", role: .destructive) {
                                store.remove(item)
                            }
                        }
                    }
                }
                .padding(.horizontal, 4)
            }
            .scrollIndicators(.never)
        }
    }

    private func emptyState(icon: String, text: LocalizedStringKey, hint: LocalizedStringKey) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.white, .gray)
                .imageScale(.large)
            Text(text)
                .foregroundStyle(.gray)
                .font(.system(.title3, design: .rounded))
                .fontWeight(.medium)
            Text(hint)
                .foregroundStyle(.gray.opacity(0.7))
                .font(.caption)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
