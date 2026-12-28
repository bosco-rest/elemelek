import SwiftUI
import AppKit
import ElemelekCore

struct DetailView: View {
    @Environment(\.zoomFactor) var zoom
    @Environment(AppModel.self) var model
    @Binding var showSidebar: Bool

    private var roomName: String { model.rooms.first { $0.id == model.selectedRoomID }?.name ?? "" }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                header
                if let err = model.error {
                    ErrorBanner(message: err) { model.error = nil }
                }
                if let tl = model.timeline {
                    // A new room is a new list: scroll place, paging state and anchor must not carry over.
                    TimelineList(tl: tl, inThread: false).id(tl.id)
                    if let err = tl.error {
                        ErrorBanner(message: err) { tl.error = nil }
                    }
                    TypingLine(names: model.typingNames)
                    Composer(tl: tl, inThread: false)
                } else {
                    ContentUnavailableView("Select a room", systemImage: "bubble.left.and.bubble.right",
                                           description: Text("Pick a conversation on the left, or start a new one."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.background)
                }
            }
            if model.sidePanel != .none {
                Rectangle().fill(Theme.hairline).frame(width: 1)
                SidePanelView().frame(width: 390).transition(.move(edge: .trailing))
            }
        }
        .animation(.snappy(duration: 0.22), value: model.sidePanel)
    }

    @State private var roomSettings: String?

    private var header: some View {
        HStack(spacing: 10) {
            IconButton(pic: "sidebar.left", help: "Toggle sidebar") { withAnimation(.snappy) { showSidebar.toggle() } }
            if model.selectedRoomID != nil {
                Avatar(name: roomName, url: model.rooms.first { $0.id == model.selectedRoomID }?.avatarURL, size: 26)
                Text(roomName).font(Theme.font(size: zoom * 15, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
            }
            Spacer()
            if let id = model.selectedRoomID {
                IconButton(pic: "info.circle", help: "Room settings") { roomSettings = id }
                IconButton(pic: "thread", help: "Threads") {
                    Task { if model.sidePanel == .threads { model.hideSidePanel() } else { await model.showThreads() } }
                }
            }
        }
        .padding(.leading, 14).padding(.trailing, 14)
        .frame(height: 40)
        .background(Theme.background)
        .zoomsWindowOnDoubleClick().gesture(WindowDragGesture())
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
        .sheet(isPresented: Binding(get: { roomSettings != nil }, set: { if !$0 { roomSettings = nil } })) {
            if let id = roomSettings { RoomSettingsSheet(roomID: id) }
        }
    }
}

// MARK: - Timeline

struct TimelineList: View {
    @Environment(\.zoomFactor) var zoom
    @Bindable var tl: TimelineModel
    let inThread: Bool
    /// Keeps the view at the newest message, or at the row being read in history.
    @State private var holder = ScrollHolder()

    private static let space = "conversation"

    /// Lazy, so only rows near the viewport hold views and layers. The list only guesses the height of the others, and
    /// pictures and previews change it as they load; `holder` keeps the reader's place through all of that.
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    top
                    ForEach(Array(tl.rows.enumerated()), id: \.element.id) { i, r in
                        let first = MessageGrouping.showsHeader(current: r, previous: i > 0 ? tl.rows[i - 1] : nil)
                        MessageRow(tl: tl, row: r, showHeader: first, inThread: inThread)
                            .padding(.top, first ? 14 : 2)
                            .background(ScrollHolderMarker(holder: holder, id: r.id))
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.space)).minY } action: {
                                tellOfOlder()
                                holder.rowMoved(r.id, top: $0)
                            }
                            .onAppear { tellOfOlder(); holder.rowAppeared(r.id) }
                            .onDisappear { holder.rowGone(r.id) }
                    }
                }
                .padding(.horizontal, inThread ? 14 : 20).padding(.bottom, 12)
                .background(ScrollHolderAnchor(holder: holder))
                .coordinateSpace(.named(Self.space))
            }
            .onChange(of: holder.wanted) { _, row in if let row { proxy.scrollTo(row.id, anchor: .top) } }
        }
        .background(Theme.background)
        .onScrollPhaseChange { _, phase in holder.readerScrolls(phase != .idle && phase != .animating) }
        .onChange(of: tl.rows.map(\.id), initial: true) { _, ids in holder.rowsChanged(ids) }
        .onChange(of: tl.lastSent) { holder.sent() }
        .onChange(of: zoom, initial: true) { holder.zoom = zoom }
        .task(id: PageKey(nearTop: holder.nearTop, tick: tl.pageTick)) {
            // Let the older messages of the last page land first, so the offset says where the reader really is.
            // After a failed page, wait longer each time; after a few, leave it to the "Try again" link.
            guard let wait = PageRetry.delay(afterFailures: tl.pageFailures) else { return }
            // In short steps, each a turn of the main thread: when it is busy, one sleep would be over before the list
            // had its turn to lay those messages out, and a page nobody scrolled for would be asked for.
            for _ in 0..<10 where !Task.isCancelled { try? await Task.sleep(for: .milliseconds(wait / 10)) }
            guard !Task.isCancelled, holder.nearTop, !tl.hitStart else { return }
            await tl.loadMore()
        }
    }

    /// Rows of a new page report where they are before `onChange` tells that the page came; the holder must know first.
    private func tellOfOlder() {
        if holder.oldest != tl.rows.first?.id { holder.rowsChanged(tl.rows.map(\.id)) }
    }

    private struct PageKey: Equatable { var nearTop: Bool; var tick: Int }

    @ViewBuilder private var top: some View {
        if tl.hitStart {
            Text("Start of the conversation").font(Theme.font(size: zoom * 11)).foregroundStyle(Theme.dim)
                .frame(maxWidth: .infinity).padding(.vertical, 14)
        } else if tl.pageError != nil {
            HStack(spacing: 8) {
                Text("Couldn't load older messages").font(Theme.font(size: 11)).foregroundStyle(Theme.dim)
                Button("Try again") { Task { await tl.loadMore() } }.buttonStyle(.link).font(Theme.font(size: 11))
            }
            .frame(maxWidth: .infinity).padding(.vertical, 14)
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, 14)
        }
    }
}

struct MessageRow: View {
    @Environment(\.zoomFactor) var zoom
    @Environment(AppModel.self) var model
    let tl: TimelineModel
    let row: TimelineRow
    let showHeader: Bool
    let inThread: Bool
    @AppStorage(Setting.linkPreviews.key) private var linkPreviews = Setting.linkPreviews.defaultValue
    @AppStorage(Setting.showReadReceipts.key) private var showReadReceipts = Setting.showReadReceipts.defaultValue
    @AppStorage(ReadReceiptStyle.key) private var readReceiptStyle = ReadReceiptStyle.defaultValue.rawValue
    @State private var hovering = false
    @State private var showPicker = false
    @State private var confirmDelete = false

    /// A message from someone else that names you: by Matrix ID, or the pill link to it.
    private var mentionsMe: Bool {
        guard !row.isOwn, !tl.ownID.isEmpty else { return false }
        if row.text.localizedCaseInsensitiveContains(tl.ownID) { return true }
        let handle = "@" + tl.ownID.dropFirst().prefix { $0 != ":" }
        guard handle.count > 1 else { return false }
        var searchStart = row.text.startIndex
        while let range = row.text.range(of: handle, options: .caseInsensitive, range: searchStart..<row.text.endIndex) {
            let afterOK = range.upperBound == row.text.endIndex
                || !(row.text[range.upperBound].isLetter || row.text[range.upperBound].isNumber || row.text[range.upperBound] == "_")
            if afterOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    private static let time: DateFormatter = {
        let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none; return f
    }()

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if showHeader { Avatar(name: row.sender, url: row.senderAvatar, size: 34) } else { Color.clear.frame(width: 34, height: 1) }
            VStack(alignment: .leading, spacing: 3) {
                if showHeader {
                    HStack(spacing: 8) {
                        Text(row.sender).font(Theme.font(size: zoom * 13, weight: .semibold))
                            .foregroundStyle(row.isOwn ? Theme.accent : Theme.tint(for: row.sender))
                        Text(row.date.map { Self.time.string(from: $0) } ?? "")
                            .font(Theme.font(size: zoom * 11)).foregroundStyle(Theme.dim)
                    }
                }
                if let r = row.reply { ReplyQuote(reply: r) }
                if let media = row.media { MediaView(tl: tl, row: row, media: media) }
                if row.locked {
                    LockedLine(text: row.text)
                } else if !row.text.isEmpty {
                    MarkdownText(text: row.text)
                    if row.isEdited {
                        Text("(edited)").font(Theme.font(size: zoom * 11)).foregroundStyle(Theme.dim)
                    }
                }
                if linkPreviews { let links = LinkFinder.all(in: row.text); if !links.isEmpty { LinkPreviewCard(urls: links).padding(.top, 2) } }
                if !row.reactions.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(row.reactions) { c in ReactionPill(chip: c) { Task { await tl.toggleReaction(row, c.key) } } }
                    }.padding(.top, 2)
                }
                if !inThread, row.threadReplies > 0, let id = row.eventID {
                    ThreadChip(count: row.threadReplies, latest: row.threadLatest) { Task { await model.openThread(id) } }
                        .padding(.top, 4)
                }
                if showReadReceipts, !row.readReceipts.isEmpty {
                    ReadReceiptsView(receipts: row.readReceipts,
                                     style: ReadReceiptStyle(rawValue: readReceiptStyle) ?? .avatarsAndNames)
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: Theme.readingWidth, alignment: .leading)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2).padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.wash(hovering ? 0.035 : 0)))
        .background(alignment: .leading) {
            if mentionsMe {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.orange.opacity(0.12))
                    .overlay(alignment: .leading) { Rectangle().fill(Theme.orange).frame(width: 3) }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .overlay(alignment: .topTrailing) {
            if hovering || showPicker { actionBar.padding(.trailing, 8).offset(y: -14).transition(.opacity) }
        }
        .onHover { hovering = $0 }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu { menuItems }
        .confirmationDialog("Delete this message?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { Task { await tl.delete(row) } }
        } message: { Text("This can't be undone.") }
    }

    // MARK: Actions

    private var actionBar: some View {
        HStack(spacing: 0) {
            ForEach(["👍", "❤️", "😂"], id: \.self) { e in
                Button { Task { await tl.toggleReaction(row, e) } } label: {
                    Text(e).font(.system(size: 15)).frame(width: 28, height: 28).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            IconButton(pic: "smiling_face", help: "React", size: 28) { showPicker = true }
                .popover(isPresented: $showPicker, arrowEdge: .bottom) {
                    EmojiPickerLoader(tl: tl) { e in showPicker = false; Task { await tl.toggleReaction(row, e) } }
                }
            Rectangle().fill(Theme.hairline).frame(width: 1, height: 16).padding(.horizontal, 3)
            IconButton(pic: "right_arrow_curving_left", help: "Reply", size: 28) { tl.replyingTo = row; tl.editing = nil }
            if !inThread, let id = row.eventID {
                IconButton(pic: "thread", help: "Reply in thread", size: 28) { Task { await model.openThread(id) } }
            }
            if row.isOwn && row.isEditable {
                IconButton(pic: "pencil", help: "Edit", size: 28) { tl.editing = row; tl.replyingTo = nil }
            }
            Menu { menuItems } label: {
                Text("•••").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.dim).frame(width: 28, height: 28)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 28).help("More")
        }
        .padding(.horizontal, 4).padding(.vertical, 2)
        .chrome(radius: 12)
    }

    @ViewBuilder private var menuItems: some View {
        Button("Reply") { tl.replyingTo = row; tl.editing = nil }
        if !inThread, let id = row.eventID { Button("Reply in thread") { Task { await model.openThread(id) } } }
        if row.isOwn && row.isEditable { Button("Edit") { tl.editing = row; tl.replyingTo = nil } }
        Divider()
        Button("Copy text") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(row.text, forType: .string) }
        if let link = tl.permalink(row) {
            Button("Copy link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(link, forType: .string) }
        }
        if row.eventID != nil {
            Button("Pin") { Task { await tl.pin(row) } }
            Button("Unpin") { Task { await tl.unpin(row) } }
        }
        if row.isOwn { Divider(); Button("Delete", role: .destructive) { confirmDelete = true } }
    }
}

private struct EmojiPickerLoader: View {
    let tl: TimelineModel
    let onPick: (String) -> Void
    @State private var recent: [String] = []
    var body: some View {
        EmojiPicker(recent: recent, onPick: onPick).task { recent = Array(await tl.recentEmojis().prefix(16)) }
    }
}

private struct ReactionPill: View {
    @Environment(\.zoomFactor) var zoom
    let chip: ReactionChip
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(chip.key).font(.system(size: 13))
                Text("\(chip.count)").font(Theme.font(size: zoom * 12, weight: chip.mine ? .semibold : .regular))
                    .foregroundStyle(chip.mine ? Theme.accent : Theme.dim)
            }
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background(Capsule().fill(chip.mine ? Theme.accent.opacity(hovering ? 0.28 : 0.20) : Theme.wash(hovering ? 0.12 : 0.07)))
            .overlay(Capsule().strokeBorder(chip.mine ? Theme.accent.opacity(0.6) : Color.clear, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
        .help(chip.names.joined(separator: ", "))
    }
}

private struct ReplyQuote: View {
    @Environment(\.zoomFactor) var zoom
    let reply: ReplyPreview
    var body: some View {
        HStack(spacing: 8) {
            Pic(name: "right_arrow_curving_left", size: 13).opacity(0.7)
            Rectangle().fill(Theme.accent.opacity(0.6)).frame(width: 2, height: 16)
            if !reply.sender.isEmpty {
                Text(reply.sender).font(Theme.font(size: zoom * 12, weight: .semibold)).foregroundStyle(Theme.tint(for: reply.sender))
            }
            Text(reply.text).font(Theme.font(size: zoom * 12)).foregroundStyle(Theme.dim).lineLimit(1)
        }
    }
}

// MARK: - Media

private struct MediaView: View {
    let tl: TimelineModel
    let row: TimelineRow
    let media: MediaInfo
    var body: some View {
        switch media.kind {
        case .image: ThumbView(row: row, tl: tl, pixels: media.pixels)
        case .video: VideoCard(tl: tl, row: row, media: media)
        case .audio, .file: FileCard(tl: tl, row: row, media: media)
        }
    }
}

private struct VideoCard: View {
    @Environment(\.zoomFactor) var zoom
    let tl: TimelineModel
    let row: TimelineRow
    let media: MediaInfo
    @State private var thumb: NSImage?
    @State private var busy = false
    var body: some View {
        Button { open() } label: {
            ZStack {
                if let thumb {
                    Image(nsImage: thumb).resizable().scaledToFill().frame(width: 320, height: 200).clipped()
                } else {
                    Rectangle().fill(Theme.wash(0.08)).frame(width: 320, height: 200)
                }
                Circle().fill(.black.opacity(0.55)).frame(width: 54, height: 54)
                    .overlay(busy ? AnyView(ProgressView().controlSize(.small).tint(.white))
                                  : AnyView(Text("▶").font(.system(size: 22)).foregroundStyle(.white).offset(x: 2)))
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(alignment: .bottomLeading) {
                Text(media.name + (media.duration.map { " · " + Self.dur($0) } ?? ""))
                    .font(Theme.font(size: zoom * 11)).foregroundStyle(.white).lineLimit(1)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.black.opacity(0.5), in: Capsule()).padding(8)
            }
        }
        .buttonStyle(.plain)
        .task(id: row.id) { thumb = await tl.videoThumbnail(row) }
    }
    private func open() {
        busy = true
        Task { if let u = await tl.download(row) { NSWorkspace.shared.open(u) }; busy = false }
    }
    static func dur(_ t: TimeInterval) -> String { String(format: "%d:%02d", Int(t) / 60, Int(t) % 60) }
}

private struct FileCard: View {
    @Environment(\.zoomFactor) var zoom
    let tl: TimelineModel
    let row: TimelineRow
    let media: MediaInfo
    @State private var busy = false
    @State private var hovering = false
    var body: some View {
        Button { open() } label: {
            HStack(spacing: 10) {
                Pic(name: media.kind == .audio ? "megaphone" : "paperclip", size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(media.isVoice ? String(localized: "Voice message") : media.name)
                        .font(Theme.font(size: zoom * 13, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                    Text(detail).font(Theme.font(size: zoom * 11)).foregroundStyle(Theme.dim)
                }
                Spacer(minLength: 0)
                if busy { ProgressView().controlSize(.small) }
            }
            .padding(10).frame(width: 300)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.wash(hovering ? 0.09 : 0.05)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
    }
    private var detail: String {
        [media.size.map(Attachment.formattedSize), media.duration.map(VideoCard.dur)].compactMap { $0 }.joined(separator: " · ")
    }
    private func open() {
        busy = true
        Task { if let u = await tl.download(row) { NSWorkspace.shared.open(u) }; busy = false }
    }
}

private struct ThreadChip: View {
    @Environment(\.zoomFactor) var zoom
    let count: Int
    let latest: String?
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Pic(name: "thread", size: 16)
                Text("Replies: \(count)").font(Theme.font(size: zoom * 12, weight: .semibold)).foregroundStyle(Theme.accent)
                if let latest {
                    Text(latest).font(Theme.font(size: zoom * 12)).foregroundStyle(Theme.dim).lineLimit(1)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Theme.accent.opacity(hovering ? 0.20 : 0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
    }
}

struct ThumbView: View {
    @Environment(AppModel.self) var model
    let row: TimelineRow
    let tl: TimelineModel
    var pixels: CGSize? = nil
    @State private var image: NSImage?
    @State private var hovering = false
    @State private var cursorPushed = false

    /// The box the picture gets, known up front when the sender gave its size, so the row never changes height.
    private var box: CGSize? {
        guard let p = pixels ?? SizeMemo.sizes[row.id], p.width > 0, p.height > 0 else { return nil }
        let s = min(360 / p.width, 360 / p.height, 1)
        return CGSize(width: max(p.width * s, 40), height: max(p.height * s, 40))
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(width: box?.width, height: box?.height)
                    .frame(maxWidth: 360, maxHeight: 360)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline))
                    .scaleEffect(hovering ? 1.01 : 1)
                    .animation(.spring(duration: 0.2), value: hovering)
                    .onHover { h in
                        hovering = h
                        if h, !cursorPushed { NSCursor.pointingHand.push(); cursorPushed = true }
                        else if !h, cursorPushed { NSCursor.pop(); cursorPushed = false }
                    }
                    .onDisappear {
                        if cursorPushed { NSCursor.pop(); cursorPushed = false }
                    }
                    .onTapGesture { model.lightbox = Lightbox(row: row, model: tl) }
            } else {
                RoundedRectangle(cornerRadius: 12).fill(Theme.wash(0.06))
                    .frame(width: box?.width ?? 200, height: box?.height ?? 130)
                    .overlay(ProgressView().controlSize(.small))
            }
        }.task(id: row.id) {
            image = await tl.image(row)
            if pixels == nil, let s = image?.size { SizeMemo.record(row.id, s) }
        }
    }
}

/// Sizes of pictures and previews once they have been laid out, so a row that scrolls away and comes back
/// reserves the same space before its content loads again.
@MainActor enum SizeMemo {
    static var sizes: [String: CGSize] = [:]

    static func record(_ key: String, _ size: CGSize) {
        if sizes.count >= 2000 { sizes.removeAll() }
        sizes[key] = size
    }
}

// MARK: - Composer

private struct TypingLine: View {
    @Environment(\.zoomFactor) var zoom
    let names: [String]
    var text: String {
        switch names.count {
        case 0: return ""
        case 1: return String(localized: "\(names[0]) is typing…")
        case 2: return String(localized: "\(names[0]) and \(names[1]) are typing…")
        default: return String(localized: "Several people are typing…")
        }
    }
    var body: some View {
        Text(text).font(Theme.font(size: zoom * 11)).foregroundStyle(Theme.dim)
            .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading).padding(.horizontal, 22)
            .background(Theme.background)
    }
}

struct Composer: View {
    @Environment(\.zoomFactor) var zoom
    @Environment(AppModel.self) var model
    @Bindable var tl: TimelineModel
    let inThread: Bool
    @State private var draft = ""
    @State private var dropTargeted = false
    @State private var submitting = false
    @FocusState private var focused: Bool

    private var canSend: Bool {
        !submitting && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !tl.attachments.isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let r = tl.replyingTo ?? tl.editing {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 2).fill(Theme.accent).frame(width: 3, height: 28)
                    VStack(alignment: .leading, spacing: 1) {
                        Text((tl.editing != nil ? String(localized: "Editing: ") : String(localized: "Replying to: ")) + r.sender)
                            .font(Theme.font(size: zoom * 11, weight: .semibold)).foregroundStyle(Theme.accent)
                        Text(r.text.isEmpty ? (r.media?.name ?? "") : r.text).font(Theme.font(size: zoom * 12)).foregroundStyle(Theme.dim).lineLimit(1)
                    }
                    Spacer()
                    IconButton(pic: "cross_mark", help: "Cancel", size: 24) {
                        let wasEditing = tl.editing != nil
                        tl.replyingTo = nil; tl.editing = nil
                        if wasEditing { draft = "" }
                    }
                }.padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 2)
            }
            if !tl.attachments.isEmpty { AttachmentStrip(tl: tl).padding(.horizontal, 12).padding(.top, 10) }
            HStack(alignment: .bottom, spacing: 6) {
                IconButton(pic: "paperclip", help: "Attach files", size: 32) { pick() }
                TextField(LocalizedStringKey(placeholder), text: $draft, axis: .vertical)
                    .textFieldStyle(.plain).font(Theme.font(size: zoom * 14)).lineLimit(1...8)
                    .padding(.vertical, 6)
                    .focused($focused)
                    .onSubmit(send)
                    .onKeyPress(.upArrow) {
                        guard let last = ComposerEdit.arrowUpTarget(
                            rows: tl.rows, draft: draft,
                            isEditing: tl.editing != nil, isReplying: tl.replyingTo != nil,
                            hasAttachments: !tl.attachments.isEmpty)
                        else { return .ignored }
                        tl.editing = last
                        tl.replyingTo = nil
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        guard ComposerEdit.shouldCancelComposeOnEscape(
                            isEditing: tl.editing != nil, isReplying: tl.replyingTo != nil)
                        else { return .ignored }
                        let wasEditing = tl.editing != nil
                        tl.replyingTo = nil; tl.editing = nil
                        if wasEditing { draft = "" }
                        return .handled
                    }
                if tl.sending { ProgressView().controlSize(.small).frame(width: 32, height: 32) }
                Button(action: send) {
                    Pic(name: "outbox_tray", size: 18)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(canSend ? Theme.accent.opacity(0.9) : Theme.wash(0.08)))
                }
                .buttonStyle(.plain).disabled(!canSend)
            }
            .padding(.horizontal, 8).padding(.vertical, 8)
        }
        .chrome()
        .overlay(RoundedRectangle(cornerRadius: Theme.chromeRadius, style: .continuous)
            .strokeBorder(Theme.accent, lineWidth: dropTargeted ? 2 : 0))
        .padding(.horizontal, 16).padding(.bottom, 14).padding(.top, 6)
        .background(Theme.background)
        .dropDestination(for: URL.self) { urls, _ in tl.addFiles(urls); return !urls.isEmpty } isTargeted: { dropTargeted = $0 }
        .onChange(of: draft) { _, d in if !inThread { model.typingChanged(!d.isEmpty) } }
        .onChange(of: tl.editing) { _, e in if let e { draft = e.text } }
        .onChange(of: focused) { _, f in
            if f {
                let weakTL = tl
                PasteRouter.current = { [weak weakTL] in weakTL?.addAttachments($0) }
            }
        }
        .onAppear { PasteRouter.install() }
    }

    private var placeholder: String {
        if !tl.attachments.isEmpty { return "Add a caption…" }
        return inThread ? "Reply in thread…" : "Write a message"
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK { tl.addFiles(panel.urls) }
    }

    private func send() {
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend else { return }
        submitting = true
        Task {
            let ok = await tl.send(t)
            submitting = false
            if ok { draft = "" }
        }
    }
}

struct ErrorBanner: View {
    @Environment(\.zoomFactor) var zoom
    let message: String
    let dismiss: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.red)
            Text(message).font(Theme.font(size: zoom * 12)).foregroundStyle(Theme.text).lineLimit(2)
            Spacer(minLength: 0)
            IconButton(pic: "cross_mark", help: "Dismiss", size: 22, action: dismiss)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Theme.red.opacity(0.12))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.red.opacity(0.25)).frame(height: 1) }
    }
}

/// What is about to be sent, as chips above the field; the cross takes one out.
private struct AttachmentStrip: View {
    @Environment(\.zoomFactor) var zoom
    @Bindable var tl: TimelineModel
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(tl.attachments) { a in
                    HStack(spacing: 8) {
                        if let t = a.thumbnail {
                            Image(nsImage: t).resizable().scaledToFill().frame(width: 40, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        } else {
                            Pic(name: a.kind == .audio ? "megaphone" : "paperclip", size: 26).frame(width: 40, height: 40)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(a.name).font(Theme.font(size: zoom * 12, weight: .medium)).foregroundStyle(Theme.text).lineLimit(1).frame(maxWidth: 160, alignment: .leading)
                            Text(Attachment.formattedSize(a.size)).font(Theme.font(size: zoom * 11)).foregroundStyle(Theme.dim)
                        }
                        IconButton(pic: "cross_mark", help: "Remove", size: 22) { tl.removeAttachment(a) }
                    }
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.wash(0.07)))
                }
            }
        }
        if tl.attachments.contains(where: { $0.kind == .image }) {
            Toggle("Send in original quality (HD)", isOn: $tl.sendOriginal)
                .toggleStyle(.checkbox).font(Theme.font(size: zoom * 12)).foregroundStyle(Theme.dim)
        }
        }
    }
}

/// A message that cannot be read yet: quiet, in the secondary colour, with the reason.
struct LockedLine: View {
    @Environment(\.zoomFactor) var zoom
    let text: String
    var body: some View {
        Label { Text(text).italic() } icon: { Image(systemName: "lock.fill").imageScale(.small) }
            .font(Theme.font(size: zoom * 12)).foregroundStyle(Theme.dim)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(Theme.wash(0.05)))
            .help("Elemelek asks your other sessions and the key backup for the key; the message updates by itself when it arrives.")
    }
}
