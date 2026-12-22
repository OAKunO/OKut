import SwiftUI
import OKutCore

struct VideoChatPanel: View {
    let editor: Editor
    @Bindable var chat: VideoChat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            PanelTitle(title: "视频对话", icon: "bubble.left.and.sparkles") {
                ChatUsageButton(meter: chat.meter)
                Button { chat.setOpen(false, reduceMotion: reduceMotion) } label: { Image(systemName: "sidebar.right") }
                    .buttonStyle(.plain).accessibilityLabel("收起视频对话")
            }
            Rectangle().fill(Style.line).frame(height: 1)
            ChatJobsView(editor: editor, chat: chat)
            Divider()
            ChatHistoryView(editor: editor, chat: chat)
            ChatComposer(editor: editor, chat: chat)
        }
        .foregroundStyle(Style.ink)
        .background(Style.white)
    }
}

private struct ChatHistoryView: View {
    let editor: Editor
    let chat: VideoChat
    @State private var followsLatest = true

    var body: some View {
        let requests = Dictionary(chat.turns.filter { $0.role == "user" }.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if chat.turns.isEmpty {
                        Text("可以让 AI 设计分镜、剪口播，或从链接的文件夹看素材、按文案选片。")
                            .font(.callout).foregroundStyle(Style.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(chat.turns) { turn in
                        VStack(alignment: .leading, spacing: 4) {
                            VStack(alignment: .leading, spacing: 4) {
                                if turn.role == "assistant", let id = turn.requestID, let original = requests[id] {
                                    Button { proxy.scrollTo(id, anchor: .center) } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: "arrowshape.turn.up.left")
                                            Text(verbatim: original).lineLimit(2).multilineTextAlignment(.leading)
                                        }
                                        .font(.caption).foregroundStyle(Style.muted)
                                        .padding(.bottom, 2).contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain).help(original)
                                    .accessibilityLabel("查看原消息，" + original)
                                }
                                Text(turn.text).textSelection(.enabled)
                                if turn.pending == true, let sequence = turn.sequence {
                                    ForEach(Array(sequence.requests.enumerated()), id: \.offset) { index, task in
                                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                                            Image(systemName: index < sequence.receipts.count ? "checkmark.circle.fill" :
                                                  (index == sequence.receipts.count ? "circle.dotted" : "circle"))
                                            Text(task).lineLimit(2)
                                        }
                                        .font(.caption).foregroundStyle(Style.muted)
                                    }
                                }
                                if let shots = turn.shots, let request = turn.requestID {
                                    StoryboardProgress(shots: shots, editor: editor, request: request)
                                }
                                if turn.role == "assistant", let id = turn.target, let segment = editor.draft.aiVideoSegments.first(where: { $0.id == id }) {
                                    Button { editor.selectAISegment(segment) } label: {
                                        Label(segment.name, systemImage: "scope").font(.caption)
                                    }.buttonStyle(.link)
                                }
                            }
                            .padding(9)
                            .background(turn.role == "user" ? Style.warm.opacity(0.55) : Style.surface,
                                        in: RoundedRectangle(cornerRadius: 9))
                            .frame(maxWidth: .infinity, alignment: turn.role == "user" ? .trailing : .leading)
                            if turn.pending == true, let job = chat.jobs.first(where: { $0.id == turn.id }), !job.acknowledged {
                                HStack(spacing: 5) {
                                    ProgressView().controlSize(.mini)
                                    Text(job.progress.isEmpty ? "正在思考…" : job.progress).font(.caption).foregroundStyle(Style.muted)
                                }
                            }
                        }
                        .id(turn.id)
                    }
                    Color.clear.frame(height: 1).id("chat-end").accessibilityHidden(true)
                }.padding(12)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onScrollPhaseChange { _, phase, context in
                guard phase == .idle || phase == .interacting else { return }
                let g = context.geometry
                followsLatest = g.visibleRect.maxY >= g.contentSize.height - 24
            }
            .onChange(of: chat.turns.last?.id) {
                if followsLatest { proxy.scrollTo("chat-end", anchor: .bottom) }
            }
        }
    }
}

private struct ChatComposer: View {
    let editor: Editor
    @Bindable var chat: VideoChat
    @State private var focusRequest = 0

    var body: some View {
        VStack(spacing: 0) {
            if let issue = chat.saveError ?? chat.workspace.issue { Text(issue).font(.caption).foregroundStyle(.red) }
            Divider()
            if !editor.chatClipLinks.isEmpty {
                ChatLinkedClipsView(links: editor.chatClipLinks, jump: editor.jumpToLinkedClip)
                    .padding(.horizontal, 10)
                    .padding(.top, 7)
            }
            if chat.isChoosingModel {
                modelChoices.padding(.horizontal, 10).padding(.top, 6)
            }
            HStack(alignment: .bottom, spacing: 6) {
                Button {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = true
                    panel.allowsMultipleSelection = false
                    panel.prompt = "链接素材"
                    if panel.runModal() == .OK, let source = panel.url {
                        chat.input += (chat.input.isEmpty ? "" : "\n") + "素材来源「" + source.path + "」\n"
                        focusRequest += 1
                    }
                } label: { Image(systemName: "paperclip") }
                .buttonStyle(.plain).accessibilityLabel("链接视频或素材文件夹").help("链接视频或素材文件夹")
                ScrollableTextInput(text: $chat.input, placeholder: "Submit anything",
                                    label: "视频对话输入", lines: 1...5, focusRequest: focusRequest) {
                    if chat.isChoosingModel, let first = matchingModels.first { chat.chooseModel(first) }
                    else { chat.send(in: editor) }
                }
                Button { chat.send(in: editor) } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    .buttonStyle(.plain).foregroundStyle(Style.gold)
                    .disabled(chat.isChoosingModel || chat.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("发送视频要求").help("发送")
            }
            .padding(10).background(Style.surface, in: RoundedRectangle(cornerRadius: 8)).padding(.horizontal, 10).padding(.top, 7)
            HStack {
                Button {
                    if chat.input.isEmpty { chat.input = "/"; focusRequest += 1 }
                } label: {
                    Label(chat.selectedModel.name, systemImage: "cpu").font(.caption2).foregroundStyle(Style.muted)
                }
                .buttonStyle(.plain).disabled(!chat.input.isEmpty)
                Spacer()
                Button { chat.send(in: editor, asManuscript: true) } label: {
                    Label("剪口播", systemImage: "scissors").font(.caption2)
                }
                .buttonStyle(.plain).foregroundStyle(Style.ink)
                .disabled(chat.isChoosingModel || chat.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("把输入框全文作为口播稿，自动裁切原声并生成字幕")
                Button { chat.workspace.reveal() } label: { Label("AI 工作区", systemImage: "folder").font(.caption2) }
                    .buttonStyle(.plain).foregroundStyle(Style.muted)
            }.padding(.horizontal, 12).padding(.vertical, 5)
        }
        .onAppear { focusRequest += 1 }
    }

    private var matchingModels: [ChatModelChoice] {
        let query = String(chat.input.dropFirst())
        return ChatModelLibrary.shared.choices.filter { p in
            query.isEmpty || p.name.localizedCaseInsensitiveContains(query) || p.model.localizedCaseInsensitiveContains(query)
        }
    }

    private var modelChoices: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                if matchingModels.isEmpty { Text("没有匹配的模型配置").font(.caption).foregroundStyle(Style.muted) }
                ForEach(matchingModels) { profile in
                    Button {
                        chat.chooseModel(profile)
                        focusRequest += 1
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(verbatim: profile.name).font(.callout)
                                Text(verbatim: profile.model).font(.caption2).foregroundStyle(Style.muted)
                            }
                            Spacer()
                            if chat.selectedModel.id == profile.id { Image(systemName: "checkmark") }
                        }
                        .padding(.horizontal, 7).frame(height: 34).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("使用" + profile.name)
                }
            }
        }.frame(height: CGFloat(max(1,min(4,matchingModels.count))) * 36)
        .background(Style.surface, in: RoundedRectangle(cornerRadius: 6))
    }

}

private struct ChatUsageButton: View {
    let meter: ChatUsageMeter
    @State private var showsUsage = false

    var body: some View {
        let usage = meter.confirmed
        let estimate = meter.estimated
        let total = meter.hasReport || estimate || !meter.unmeteredHistory ? meter.total : nil
        return Button { showsUsage.toggle() } label: {
            HStack(spacing: 4) {
                ChatTokenCounter(total: total)
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
                Text("tokens")
            }
            .font(.caption2).foregroundStyle(Style.muted)
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(Style.surface, in: Capsule())
        }
        .buttonStyle(.plain)
        .help("查看本草稿的视频对话用量")
        .accessibilityLabel("视频对话 Token 用量")
        .accessibilityValue((estimate ? "估算 " : "") + (total?.formatted() ?? "—"))
        .popover(isPresented: $showsUsage) {
            VStack(alignment: .leading, spacing: 9) {
                Text("本草稿对话用量").font(.headline)
                if meter.hasReport {
                    Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 5) {
                        usageRow("输入", usage.input)
                        usageRow("其中缓存命中", usage.cached)
                        usageRow("输出", usage.output)
                        Divider()
                        usageRow("合计", usage.total)
                    }
                }
                Text("生成时显示估算用量，收到模型回报后更新为实际用量。")
                    .font(.caption).foregroundStyle(Style.muted).fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 210, alignment: .leading).padding(12)
        }
    }

    private func usageRow(_ label: String, _ count: Int) -> some View {
        GridRow {
            Text(label)
            Text(verbatim: count.formatted()).monospacedDigit().gridColumnAlignment(.trailing)
        }.font(.callout)
    }

}

private struct ChatJobsView: View {
    let editor: Editor
    let chat: VideoChat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsJobs = false

    var body: some View {
        let rowHeight = 44.0
        let visibleRows = showsJobs ? min(chat.jobs.count, 3) : 0
        return VStack(spacing: 0) {
            Button { showsJobs.toggle() } label: {
                HStack(spacing: 7) {
                    Image(systemName: "list.bullet")
                    Text("\(chat.jobs.count) 个任务进行中").monospacedDigit()
                    Spacer()
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(visibleRows > 0 ? 90 : 0))
                }
                .font(.callout)
                .padding(.horizontal, 12).frame(height: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(showsJobs ? "已展开" : "已收起")
            .disabled(chat.jobs.isEmpty)
            ZStack(alignment: .top) {
                if visibleRows > 0 {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(chat.jobs) { job in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(job.title).font(.callout).lineLimit(1).help(job.request)
                                        Text(status(of: job)).font(.caption).foregroundStyle(Style.muted).lineLimit(1)
                                    }
                                    Spacer()
                                    Button { chat.stop(job, in: editor) } label: {
                                        Image(systemName: "stop.circle")
                                    }
                                    .buttonStyle(.plain).disabled(job.phase == .stopping)
                                    .accessibilityLabel("停止任务：\(job.title)").help("停止此任务")
                                }
                                .padding(.horizontal, 12).frame(height: rowHeight)
                            }
                        }
                    }
                    .frame(height: CGFloat(min(chat.jobs.count, 3)) * rowHeight)
                    .transition(.opacity)
                }
            }
            .frame(height: CGFloat(visibleRows) * rowHeight, alignment: .top)
            .clipped()
            .allowsHitTesting(visibleRows > 0)
            .accessibilityHidden(visibleRows == 0)
        }
        .background(Style.surface)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: visibleRows)
        .onChange(of: chat.jobs.isEmpty) { _, empty in if empty { showsJobs = false } }
    }

    private func status(of job: VideoChat.Job) -> String {
        switch job.phase {
        case .planning: return "正在分析要求…"
        case .cuttingSpeech, .reviewingFootage: return job.progress
        case .waiting: return job.isShot ? "等待制作…" : "等待前一项修改…"
        case .rendering: return job.target.flatMap { editor.aiVideoStatus[$0] } ?? "正在制作…"
        case .stopping: return "正在停止…"
        }
    }
}

private struct StoryboardProgress: View {
    let shots: [VideoChat.ShotReceipt]
    let editor: Editor
    let request: UUID
    @State private var expanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(shots.enumerated()), id: \.element.id) { index, shot in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Button {
                                if let segment = segment(for: shot.id) { editor.selectAISegment(segment) }
                            } label: {
                                Text("\(index + 1). \(shot.title)").multilineTextAlignment(.leading)
                            }
                            .buttonStyle(.link).disabled(segment(for: shot.id) == nil)
                            Spacer(minLength: 4)
                            Text(shot.state.label).foregroundStyle(Style.muted)
                            if shot.state.isActive, let job = editor.videoChat.jobs.first(where: { $0.id == shot.id }) {
                                Button { editor.videoChat.stop(job, in: editor) } label: { Image(systemName: "stop.circle") }
                                    .buttonStyle(.plain).disabled(job.phase == .stopping).accessibilityLabel("停止" + shot.title)
                            }
                        }
                        if shot.state == .failed, let detail = shot.detail {
                            Text(detail).foregroundStyle(Style.muted).textSelection(.enabled)
                        }
                    }
                    .help(shot.detail ?? shot.title)
                }
                if shots.contains(where: { $0.state.isActive }) {
                    Button("停止剩余分镜") { editor.videoChat.stopStoryboard(request, in: editor) }.buttonStyle(.link)
                }
            }
        } label: {
            Text("分镜 · \(shots.filter { $0.state == .completed }.count)/\(shots.count) 段已回填")
        }
        .font(.caption)
    }

    private func segment(for id: UUID) -> AIVideoSegment? {
        editor.draft.aiVideoSegments.first { $0.id == id }
    }
}

private struct ChatLinkedClipsView: View {
    let links: [ChatClipLink]
    let jump: (ChatClipLink) -> Void
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var summary: String {
        let counts = Dictionary(grouping: links, by: \.kind)
        let parts = ChatClipLink.Kind.allCases.compactMap { kind -> String? in
            guard let items = counts[kind] else { return nil }
            return "\(items.count) \(kind.countLabel)"
        }
        return "已链接 " + parts.joined(separator: "、")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.20)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "link").foregroundStyle(Style.gold)
                    Text(verbatim: summary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8).padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(summary)
            .accessibilityValue(expanded ? "已展开" : "已收起")
            if expanded {
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(links) { clip in
                            linkedRow(clip)
                        }
                    }
                }
                .frame(minHeight: 0, idealHeight: listHeight, maxHeight: listHeight)
                .transition(.opacity)
            }
        }
        .background(Style.surface, in: RoundedRectangle(cornerRadius: 7))
    }

    private func linkedRow(_ clip: ChatClipLink) -> some View {
        let label = "定位到\(clip.name)，\(clip.trackName)，第 \(clip.startFrame) 至 \(clip.endFrame) 帧"
        return Button { jump(clip) } label: {
            HStack(spacing: 7) {
                Image(systemName: clip.kind.icon)
                    .foregroundStyle(Style.muted).frame(width: 15)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: clip.name).lineLimit(1).help(clip.name)
                    Text(verbatim: "\(clip.trackName) · 第 \(clip.startFrame)–\(clip.endFrame) 帧")
                        .foregroundStyle(Style.muted).monospacedDigit()
                }
                Spacer(minLength: 0)
                Image(systemName: "scope").foregroundStyle(Style.muted)
            }
            .font(.caption).padding(.horizontal, 8).frame(height: 37)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help("跳到片段开头，保留当前多选")
    }

    private var listHeight: CGFloat { CGFloat(min(links.count, 3)) * 37 }
}

private extension ChatClipLink.Kind {
    var countLabel: String {
        switch self {
        case .video: "条视频"
        case .audio: "条音频"
        case .text: "条文本"
        case .image: "张图片"
        }
    }

    var icon: String {
        switch self {
        case .video: Media.Kind.video.icon
        case .audio: Media.Kind.audio.icon
        case .text: Media.Kind.text.icon
        case .image: Media.Kind.image.icon
        }
    }
}
