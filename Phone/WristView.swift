import SwiftUI
import AVFoundation
import WristCore

// Foreground maintenance only checks recordings that were previously cached on
// this phone. Browsing the wrist page remains the opt-in to download recordings.
enum WristPhoneLibrary {
    static let archive = try? Archive(Archive.base)
    static let cloud = archive.map { PrivateSync(store:$0) }

    static func ageCachedAudio() async {
        guard PrivateSync.configured, FileManager.default.fileExists(atPath:Archive.base.path),
              let cloud else { return }
        await cloud.refreshCachedRetirements()
    }
}

struct WristView: View {
    @Environment(\.dismiss) private var dismiss
    @State var sessions = [Session]()
    @State var status = "手表独立采集，手机不使用麦克风"
    @State var revision = 0
    @State var pulling = false
    let archive = WristPhoneLibrary.archive
    var body: some View {
        Group {
            NavigationStack {
                List {
                    Section {
                        Text(status)
                        if PrivateSync.configured {
                            Button("读取私人 iCloud 录音") { Task { await refresh() } }.disabled(pulling)
                        } else { Text("配对后手表自动同步到 Mac。手机用于配置快捷指令，无需常驻。") }
                    } footer: {
                        Text("原声保留一个月，转写与标记长期保留。完成同步并核验转写后才清理到期原声。")
                    }
                    if let archive {
                        ForEach(sessions,id:\.id) { s in
                            NavigationLink {
                                WristRecordingView(archive:archive,session:s,revision:revision)
                            } label: {
                                VStack(alignment:.leading,spacing:4) {
                                    Text(s.started.formatted())
                                    if archive.audioExpired(s.id) {
                                        Text("原声已到期 · 可读转写").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                .pineList()
                .navigationTitle("腕记")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement:.confirmationAction) { Button("完成") { dismiss() } } }
                .task {
                    sessions = archive?.sessions() ?? []
                    if PrivateSync.configured { await refresh() }
                }
            }
        }
    }
    @MainActor func refresh() async {
        guard !pulling, let archive, let sync = WristPhoneLibrary.cloud else { return }
        pulling = true
        defer { pulling = false }
        repeat {
            let result = await sync.pull()
            status = result.message
            sessions = archive.sessions()
            revision += 1
            if !result.success || !result.more { break }
        } while !Task.isCancelled
    }
}

private struct WristRecordingView: View {
    let archive: Archive
    let session: Session
    let revision: Int
    @Environment(\.scenePhase) private var phase
    @State private var clips = [Clip]()
    @State private var lines = [String:Event]()
    @State private var player: AVAudioPlayer?
    @State private var expired = false
    @State private var message = ""
    @State private var deadline: Date?

    var body: some View {
        List {
            Section {
                if expired {
                    Label("原声已到期，转写长期保留",systemImage:"text.alignleft")
                } else if let deadline {
                    Text("原声保留至 \(deadline.formatted(date:.abbreviated,time:.shortened))")
                } else {
                    Text("已收 \(clips.count) 段 · 缺 \(session.missing(clips).count) 段")
                }
                if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
                if !expired && player != nil {
                    Button("停止播放") { player?.stop(); player = nil }
                }
            }
            ForEach(clips) { c in
                VStack(alignment:.leading,spacing:6) {
                    HStack {
                        Text("\(stamp(c.startMS)) – \(stamp(c.endMS))").monospacedDigit()
                        if session.marks.contains(where:{ (c.startMS...c.endMS).contains($0) }) {
                            Image(systemName:"bookmark.fill").accessibilityLabel("手动标记")
                        }
                        Spacer()
                        if !expired {
                            Button { play(c) } label: { Label("播放",systemImage:"play.circle") }
                                .buttonStyle(.borderless)
                        }
                    }.font(.callout).foregroundStyle(.secondary)
                    if let event = lines[c.id] {
                        if let turns = event.verifiedTurns {
                            ForEach(turns.indices,id:\.self) { index in
                                WristSpeakerLine(turn:turns[index],showTime:turns.count > 1)
                            }
                        } else {
                            Text(verbatim:event.text.isEmpty ? "未识别出文字" : event.text).textSelection(.enabled)
                        }
                    } else {
                        Text("等待 Mac 转写").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle(session.started.formatted(date:.abbreviated,time:.shortened))
        .task(id:revision) { await reload() }
        .onChange(of:phase) { _,now in if now == .active { Task { await reload() } } }
        .onDisappear { player?.stop(); player = nil }
    }

    private func reload() async {
        let id = session.id
        let store = archive
        let state = await WristPhoneLibrary.cloud?.state(id)
        let snapshot = await Task.detached(priority:.userInitiated) {
            let rows = store.clips(id)
            var text = [String:Event]()
            if let state, state.id == id, let data = state.snapshot,
               let journal = try? JSONDecoder().decode(Journal.self,from:data) {
                for line in journal.sourceEvents where line.session == id && line.type == .transcript && line.refs.count == 1 {
                    text[line.refs[0]] = line
                }
            }
            return (rows,text,store.audioExpired(id))
        }.value
        guard !Task.isCancelled else { return }
        clips = snapshot.0
        lines = snapshot.1
        expired = snapshot.2
        deadline = AudioRetention.expires(session,clips:clips)
        if expired { player?.stop(); player = nil }
    }
    private func play(_ clip: Clip) {
        guard !archive.audioExpired(clip.session) else { expired = true; return }
        message = ""
        player?.stop()
        player = try? AVAudioPlayer(contentsOf:archive.audio(clip))
        if player?.play() != true { message = "这段原声暂时无法播放" }
    }
}

private struct WristSpeakerLine: View {
    let turn: SpeakerTurn
    let showTime: Bool
    var tint: Color {
        switch turn.speaker {
        case .me: return Pine.action
        case .other: return Pine.ochre
        case .unknown: return Pine.muted
        }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            HStack(spacing:7) {
                Text(turn.speaker.title)
                    .font(.subheadline.weight(.semibold)).foregroundStyle(tint)
                    .padding(.horizontal,8).padding(.vertical,3)
                    .background(tint.opacity(0.10),in:RoundedRectangle(cornerRadius:6))
                if turn.manual {
                    Image(systemName:"checkmark").font(.caption).foregroundStyle(tint).accessibilityLabel("手动确认")
                }
                if showTime { Text(turn.time).monospacedDigit().font(.caption).foregroundStyle(.secondary) }
            }
            Text(verbatim:turn.text).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
        }.frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,2)
    }
}
