import RunseCore
import SwiftData
import SwiftUI

/// Item 4 (UI redesign): Apple "个人收藏" style — 生词本 on top,
/// 最近项目 (history) below, one search box for both, no export.
/// Opened from the top-left list icon on the translate page.
/// (HistoryView and VocabView stay for Settings → 记录.)
struct FavoritesView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \VocabularyEntry.createdAt, order: .reverse) private var vocab: [VocabularyEntry]
    @Query(sort: \TransformHistory.timestamp, order: .reverse) private var history: [TransformHistory]
    @State private var searchText = ""

    private var filteredVocab: [VocabularyEntry] {
        guard !searchText.isEmpty else { return vocab }
        return vocab.filter {
            $0.sourceText.localizedCaseInsensitiveContains(searchText)
                || $0.translation.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var filteredHistory: [TransformHistory] {
        guard !searchText.isEmpty else { return history }
        return history.filter {
            $0.sourceExcerpt.localizedCaseInsensitiveContains(searchText)
                || $0.resultExcerpt.localizedCaseInsensitiveContains(searchText)
                || $0.providerName.localizedCaseInsensitiveContains(searchText)
                || $0.model.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        List {
            // F4: no whole-page empty view — when everything is empty,
            // each section shows its own empty text (preview).
            Section("个人收藏") {
                if filteredVocab.isEmpty {
                    // A1 (Apple round): the star now lives in the
                    // card's target row (only once there is a
                    // translation), so the empty text points there.
                    Text(searchText.isEmpty ? "还没有收藏。翻译后点译文旁边的星标，译文就存到这里。" : "没有匹配的收藏")
                        .foregroundStyle(.secondary)
                }
                ForEach(filteredVocab) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.sourceText)
                            .font(.body)
                        Text(item.translation)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .onDelete { offsets in
                    for offset in offsets {
                        modelContext.delete(filteredVocab[offset])
                    }
                    try? modelContext.save()
                }
            }

            Section("最近项目") {
                if filteredHistory.isEmpty {
                    Text(searchText.isEmpty ? "还没有最近项目。在首页翻一段、或在对话页用一次连续模式，就会出现在这里。" : "没有匹配的历史")
                        .foregroundStyle(.secondary)
                }
                ForEach(filteredHistory) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.resultExcerpt)
                            .font(.body)
                        HStack(spacing: 0) {
                            Text(LocalizedStringKey(item.actionRawValue.capitalized))
                            Text(" · \(item.providerName) · \(item.model)")
                            if item.totalTokens > 0 {
                                Text(" · \(item.totalTokens) token")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .onDelete { offsets in
                    for offset in offsets {
                        modelContext.delete(filteredHistory[offset])
                    }
                    try? modelContext.save()
                }
            }
        }
        .navigationTitle("个人收藏")
        .searchable(text: $searchText, prompt: "搜索收藏和最近项目")
        // F5: visible close button (preview) — the sheet had none,
        // only swipe-to-dismiss. Same "‹ ..." style as Settings.
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button("‹ 返回") { dismiss() }
            }
        }
    }
}
