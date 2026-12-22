import Foundation
import OKutCore

@MainActor
extension Editor {
    func speechInput(for session: SpeechCutSession) throws -> SpeechService.Input {
        switch session.source {
        case .clip(let source):
            let clip = source.audio.placement
            guard let asset = media(for: clip.clip.mediaID) else { throw SpeechAlignmentError.noAudio }
            return .clip(clip, asset)
        case .timeline(let timeline):
            return .timeline(timeline.mix)
        }
    }

    func recognizeGrid(_ session: SpeechCutSession, referenceTerms: String?,
                       progress: @MainActor (String) -> Void) async throws -> SpeechAlignment {
        let vocabulary = [session.vocabulary.trimmingCharacters(in: .whitespacesAndNewlines), referenceTerms ?? ""]
            .filter { !$0.isEmpty }.joined(separator: "、")
        return try await SpeechService.recognize(speechInput(for: session), vocabulary: vocabulary,
                                                 speechGrid: true, checkLists: referenceTerms != nil, progress: progress)
    }

    func acousticEvidence(for primary: SpeechCutSession, progress: @MainActor (String) -> Void) async throws -> SpeechCutSession {
        let selected = primary.phrases.flatMap(\.glyphs).filter { primary.selected.contains($0.id) }
        let blockLength = 16 * Int64(EditTime.scale)
        let blocks = Set(selected.flatMap { glyph in
            Int(glyph.time.lowerBound / blockLength)...Int(max(glyph.time.lowerBound, glyph.time.upperBound - 1) / blockLength)
        })
        let covered = Set(primary.acousticAlternativeBlocks ?? [])
        let missing = blocks.subtracting(covered).sorted()
        guard !missing.isEmpty else { return primary }
        let evidence = try await SpeechService.alternatives(speechInput(for: primary), blocks: missing, progress: progress)
        var session = primary
        session.acousticAlternativeBlocks = covered.union(missing).sorted()
        session.acousticAlternatives = ((primary.acousticAlternatives ?? []) + evidence).sorted { $0.start < $1.start }
        return session
    }

    /// Keep the working selection off the draft until the reviewed cut can be committed in one undo step.
    func cutChatManuscript(_ manuscript: String, baseline: Draft, selection: Set<UUID>, route: ChatModelRoute,
                           usage: @escaping ChatUsageHandler,
                           progress: @MainActor (String) -> Void) async throws -> String {
        guard !ManuscriptAlignment.clauses(in: manuscript).isEmpty else { throw SpeechAlignmentError.emptyManuscript }
        var session = try baseline.chatSpeechCut(for: selection)
        func checkSource() throws {
            try Task.checkCancellation()
            guard !mcpClosed, draft.canResumeSpeechCut(session), draft.speechCut == baseline.speechCut,
                  draft.renderCanvas == baseline.renderCanvas else { throw SpeechCutError.obsolete }
        }
        try checkSource()
        session.manuscript = manuscript
        session.includeCaptions = true
        if !session.reusableForManuscript {
            let terms = session.referenceTerms
            let heard = try await recognizeGrid(session, referenceTerms: terms, progress: progress)
            try checkSource()
            try session.receive(heard, referenceTerms: terms)
        }
        if !session.hasCurrentPauseMap {
            progress("正在核对原声停顿…")
            session.pauseMap = try await SpeechService.pauses(for: speechInput(for: session))
            try checkSource()
        }
        progress("正在按稿挑选录音、校字和分句…")
        let suggestion = try await SpeechSelectionClient.suggest(for: session, document: mcpDraftURL, route: route, usage: usage)
        try checkSource()
        try session.useSuggestion(suggestion)
        guard !session.selected.isEmpty else { throw AIVideoError.worker("录音里没有匹配到可保留的原话，请核对稿子和音源。") }
        session = try await acousticEvidence(for: session, progress: progress)
        try checkSource()
        progress("正在复核字幕…")
        session = try await SpeechSelectionClient.reviewAcousticAlternatives(for: session, grid: draft.frameGrid, document: mcpDraftURL, route: route, usage: usage)
        try checkSource()
        var updated = draft
        _ = try updated.applySpeechCut(session)
        let count = updated.speechCut?.generatedCaptionIDs?.count ?? 0
        guard count > 0 else { throw SpeechAlignmentError.noCompleteCaptions }
        try commitTimelineEdit(updated)
        return "已按稿剪好，保留 " + Style.duration(session.keptDuration(grid: updated.frameGrid)) + "，生成 \(count) 条可编辑字幕。按 ⌘Z 可撤销这次剪辑。"
    }
}
