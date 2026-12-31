import SwiftUI
import WristCore

struct Preferences:View {
    @ObservedObject var d:Desk
    var body:some View {
        Form {
            Section("接收手表录音") {
                if PrivateSync.configured {
                    Toggle("从同一账户的私人 iCloud 接收",isOn:$d.cloudEnabled).onChange(of:d.cloudEnabled) { _,_ in d.connect() }
                    Text(d.cloudStatus)
                    Text("自动转写还没有 Mac 接手的新录音。同账户获准设备可读取原声和转写。")
                } else { Text(d.direct ? "局域网直连 · 自动接收并转写" : "本地构建 · 未启用 iCloud") }
            }
            Section("工作目录输出") {
                OutputOptions(d:d)
                Text("关闭后停止新增。录音结束满一个月且转写核验通过后，自动清理原声，文字与标记长期保留。")
                if !d.retentionStatus.isEmpty { Text(d.retentionStatus).foregroundStyle(.secondary) }
            }
        }.formStyle(.grouped).disabled(d.demoOnly)
    }
}
struct OutputOptions:View {
    @ObservedObject var d:Desk
    var body:some View {
        Toggle("输出当前和新接收的会话",isOn:$d.output)
            .onChange(of:d.output) { _,_ in d.outputChanged() }
        Toggle("同时提供已封口的原声",isOn:$d.publishAudio)
            .disabled(!d.output).onChange(of:d.publishAudio) { _,_ in d.outputChanged() }
    }
}
struct Inbox:View {
    @ObservedObject var d:Desk
    @State private var confirm = false
    var body:some View {
        NavigationSplitView {
            List {
                Section {
                    ForEach(d.sessions,id:\.id) { s in
                        Button { d.select(s) } label: {
                            VStack(alignment:.leading,spacing:4) {
                                Text(s.started.formatted(.dateTime.month().day().hour().minute())).bold().foregroundStyle(Pine.ink)
                                Text(s.stopped ? "已结束" : "未收到结束清单").font(.caption).foregroundStyle(Pine.muted)
                            }.padding(.vertical,6).frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                        }.buttonStyle(.plain).listRowBackground(d.current?.id == s.id ? Pine.accent.opacity(0.16) : .clear)
                    }
                } header: { Text("语音记录").foregroundStyle(Pine.muted) }
            }.pineList().navigationSplitViewColumnWidth(min:200,ideal:230)
            .safeAreaInset(edge:.bottom) {
                VStack(alignment:.leading,spacing:10) {
                    Button(d.running ? "演示进行中" : "3 分钟原速演示",systemImage:"play.circle") { d.simulate() }.disabled(d.running)
                    if !d.demoOnly { SettingsLink { Label("接收与隐私",systemImage:"gearshape") } }
                }.padding()
            }
        } detail: {
            VStack(alignment:.leading,spacing:0) {
                HStack {
                    VStack(alignment:.leading,spacing:5) {
                        Text(d.isDemo || d.demoOnly ? "合成演示 · 非真人录音" : "语音同步").font(.title2.bold())
                        Text(d.progress+"    "+d.owner).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if d.isCloud && d.cloudEnabled && !d.audioExpired { Button("在此继续") { d.claim() } }
                    Menu {
                        Button("重试转写与输出") { if let s = d.current { d.enqueue(s.id) } }.disabled(d.current == nil || d.audioExpired)
                        Button("删除本机记录和输出",role:.destructive) { confirm = true }.disabled(d.running || d.current == nil)
                    } label: { Image(systemName:"ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
                }.padding()
                Divider()
                HSplitView {
                    transcript.background(Pine.paper).frame(minWidth:320)
                    AgentPanel(d:d).background(Pine.canvas).frame(minWidth:310,idealWidth:335,maxWidth:385)
                }
                Divider()
                HStack {
                    Text(d.error.isEmpty ? d.status : d.error)
                    Spacer()
                    if !d.playback.isEmpty { Button("停止播放") { d.stopPlayback() } }
                    Text(d.isDemo || d.demoOnly ? "仅合成数据" : d.isDirect ? "本机接收" : "iCloud · " + d.cloudStatus).foregroundStyle(.secondary)
                }.font(.caption).padding(12).background(Pine.canvas)
            }
        }
        .alert("删除本机整场记录？",isPresented:$confirm) {
            Button("取消",role:.cancel) {}; Button("删除",role:.destructive) { d.remove() }
        } message:{ Text("包括音频、转写与本机输出。不会清理手表、iCloud 或已被其他工具复制的数据。") }
    }
    var transcript:some View {
        VStack(alignment:.leading,spacing:8) {
            Label("原文与录音",systemImage:"waveform").font(.headline)
            if let s = d.current {
                if !d.isDemo {
                    Group {
                        if d.audioExpired {
                            Label("原声已到期 · 转写与标记长期保留",systemImage:"text.alignleft")
                        } else if let end = d.audioDeadline {
                            Text("原声保留至 \(end.formatted(date:.abbreviated,time:.shortened)) · 文字长期保留")
                        } else {
                            Text("录音结束后保留原声一个月 · 文字长期保留")
                        }
                    }.font(.callout).foregroundStyle(.secondary)
                }
                if !s.missing(d.clips).isEmpty { Text("待补序号 \(String(describing:s.missing(d.clips).prefix(20)))").foregroundStyle(Pine.coral) }
                ForEach(s.gaps.indices,id:\.self) { i in
                    Text("中断 \(stamp(s.gaps[i].fromMS))–\(stamp(s.gaps[i].toMS))").foregroundStyle(Pine.coral)
                }
            }
            ScrollView {
                LazyVStack(alignment:.leading,spacing:6) {
                    if d.clips.isEmpty {
                        ContentUnavailableView(d.running ? "第一批约在 1 分钟后到达" : "等待手表或合成语音",systemImage:"mic",
                            description:Text("收到片段后即可回放和离线转写。"))
                    }
                    ForEach(d.clips) { c in
                        let t = d.journal.entries.first(where:{ $0.type == .transcript && $0.refs == [c.id] })
                        VStack(alignment:.leading,spacing:6) {
                            HStack {
                                if d.audioExpired {
                                    Text("\(stamp(c.startMS)) – \(stamp(c.endMS))").monospacedDigit().foregroundStyle(.secondary)
                                } else {
                                    Button { d.play(c.id) } label: {
                                        Label("\(stamp(c.startMS)) – \(stamp(c.endMS))",systemImage:"play.circle.fill")
                                    }.buttonStyle(.plain).foregroundStyle(Pine.accent).monospacedDigit()
                                }
                                if d.current?.marks.contains(where:{ (c.startMS..<c.endMS).contains($0) }) == true {
                                    Label("标记",systemImage:"bookmark.fill").font(.caption)
                                }
                            }
                            if let t, let turns = t.verifiedTurns {
                                ForEach(turns.indices,id:\.self) { i in
                                    SpeakerLine(d:d,event:t,turn:turns[i],index:i,showTime:turns.count > 1)
                                }
                            } else {
                                Text(verbatim:t.map { $0.text.isEmpty ? "未识别出文字" : $0.text } ?? "已收音频 · 待转写")
                                    .textSelection(.enabled)
                            }
                        }.padding(10).frame(maxWidth:.infinity,alignment:.leading)
                            .background(d.selected == c.id ? Pine.accent.opacity(0.12) : .clear,in:RoundedRectangle(cornerRadius:10))
                    }
                }
            }
        }.padding()
    }
}
struct AgentPanel:View {
    @ObservedObject var d: Desk
    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:16) {
                if !d.isDemo && !d.demoOnly {
                    VoicePanel(d:d)
                    Divider()
                }
                Label("工作目录输出",systemImage:"folder").font(.headline)
                if d.isDemo || d.demoOnly {
                    Text("合成样本写入 DemoFeed，和真实录音分开。").foregroundStyle(.secondary)
                } else {
                    OutputOptions(d:d)
                    Text("关闭后停止更新。已归档的文字长期保留，到期原声仍会清理。").font(.callout).foregroundStyle(.secondary)
                }
                if let m = d.manifest {
                    Divider()
                    LabeledContent("已写入事件",value:String(m.eventCount))
                    LabeledContent("等待转写",value:String(m.pendingTranscription.count))
                    LabeledContent("最近写入",value:m.updatedAt.formatted(date:.omitted,time:.standard))
                    LabeledContent("原声索引",value:m.audioExpiredAt != nil ? "已到期" : m.includesAudio ? "已提供" : "未提供")
                    Text("写入成功表示本机文件已就绪，主 Agent 的读取进度单独记录。").font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                Text(d.feed.base.appendingPathComponent("sessions").path).font(.system(.caption,design:.monospaced)).textSelection(.enabled)
                Button("打开会话目录",systemImage:"folder") {
                    if let id = d.current?.id { NSWorkspace.shared.open(d.feed.folder(id)) }
                }.disabled(d.manifest == nil)
                Group {
                    Label("manifest.json　同步状态",systemImage:"list.bullet")
                    Label("events.jsonl　增量事件",systemImage:"arrow.down.doc")
                    Label("transcript.md　原文",systemImage:"text.alignleft")
                    Label("notes.md　标记与缺口",systemImage:"bookmark")
                    if d.manifest?.includesAudio == true { Label("audio.json　原声索引",systemImage:"waveform") }
                }.font(.callout)
            }.padding().frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}

private struct SpeakerLine: View {
    @ObservedObject var d: Desk
    let event: Event
    let turn: SpeakerTurn
    let index: Int
    let showTime: Bool
    var tint: Color {
        switch turn.speaker {
        case .me: return Pine.action
        case .other: return Pine.ochre
        case .unknown: return Pine.muted
        }
    }
    var badge: some View {
        HStack(spacing:4) {
            if turn.manual { Image(systemName:"checkmark") }
            Text(turn.speaker.title)
            if d.canAdjustSpeakers { Image(systemName:"chevron.down").font(.caption2) }
        }
        .font(.callout.weight(.semibold)).foregroundStyle(tint)
        .padding(.horizontal,7).padding(.vertical,3)
        .background(tint.opacity(0.10),in:RoundedRectangle(cornerRadius:6))
    }
    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            HStack(spacing:6) {
                if d.canAdjustSpeakers {
                    Menu {
                        ForEach(VoiceLabel.allCases,id:\.self) { option in
                            Button {
                                d.correctSpeaker(event,at:index,to:option)
                            } label: {
                                if turn.manual && option == turn.speaker { Label(option.title,systemImage:"checkmark") }
                                else { Text(option.title) }
                            }
                        }
                    } label: { badge }
                    .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).fixedSize()
                    .accessibilityLabel("更正说话人，当前为" + turn.speaker.title)
                    .help("修改这句话的说话人，手动标记会保留")
                } else { badge }
                if showTime { Text(turn.time).monospacedDigit().font(.caption).foregroundStyle(.secondary) }
            }
            Text(verbatim:turn.text).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}

private struct VoicePanel: View {
    @ObservedObject var d: Desk
    @State private var settings = false
    var body: some View {
        VStack(alignment:.leading,spacing:9) {
            HStack {
                Label("说话人",systemImage:"person.wave.2").font(.headline)
                Spacer()
                Button(d.voiceInfo == nil ? "设置我的声音" : "管理声音") { settings = true }
                    .controlSize(.small)
            }
            if d.voiceInfo != nil {
                Label("新录音自动标记",systemImage:"checkmark.circle.fill")
                    .font(.callout.weight(.medium)).foregroundStyle(Pine.accent)
                Text("我、其他人或未确定。原声到期前可点标签纠正。")
                    .font(.callout).foregroundStyle(.secondary)
                if d.labeling != nil {
                    HStack { ProgressView().controlSize(.small); Text("正在补标说话人…") }
                } else if d.current != nil && !d.audioExpired && d.hasSpeech {
                    Button("补标本场",systemImage:"person.crop.circle.badge.checkmark") { d.backfillSpeakers() }
                        .disabled(!d.canAdjustSpeakers)
                        .help("只用本场已有原声补标。保留原文、校订和手动标签。")
                    if !d.canAdjustSpeakers {
                        Text("收齐后，可在负责转写的 Mac 上补标。").font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("选一段只有自己说话的录音，以后自动区分你和其他人。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !d.voiceNotice.isEmpty {
                Text(d.voiceNotice).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        }
        .sheet(isPresented:$settings) { VoiceSettings(d:d) }
        .task { await d.refreshVoice() }
    }
}

private struct VoiceSettings: View {
    @ObservedObject var d: Desk
    @Environment(\.dismiss) private var dismiss
    @State private var ids = Set<String>()
    @State private var confirmed = false
    @State private var confirmRemoval = false
    @State private var changing = false
    var chosen: [Clip] { d.clips.filter { ids.contains($0.id) } }
    var selecting: Bool { d.voiceInfo == nil || changing }
    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Label("我的声音",systemImage:"person.wave.2").font(.title2.bold())
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).disabled(d.voiceBusy)
            }
            if let info = d.voiceInfo {
                HStack {
                    VStack(alignment:.leading,spacing:3) {
                        Text("已开启自动标记").font(.headline).foregroundStyle(Pine.accent)
                        Text("从 \(info.createdAt.formatted(date:.abbreviated,time:.shortened)) 起的新录音")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(changing ? "取消更换" : "更换样本") { changing.toggle(); confirmed = false; ids.removeAll() }
                    Button("删除样本",role:.destructive) { confirmRemoval = true }
                }.disabled(!d.profileEditable)
            }
            Text("声音特征只保存在这台 Mac 的钥匙串里。说话人标签随转写同步。录音按原规则保留一个月。")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if selecting {
                Divider()
                if let s = d.current, d.canEnrollCurrent || d.voiceBusy {
                    HStack {
                        Text("从本场选取样本").font(.headline)
                        Spacer()
                        if !d.clips.isEmpty && d.clips.count <= 8 {
                            Button(ids.count == d.clips.count ? "清空选择" : "全选") {
                                ids = ids.count == d.clips.count ? [] : Set(d.clips.map(\.id))
                            }
                        }
                    }
                    Text("选 20–30 秒清晰的独白，最多 8 段。请避开旁人讲话、电视和音乐。").foregroundStyle(.secondary)
                    List(d.clips) { c in
                        HStack {
                            Toggle(isOn:Binding(get:{ids.contains(c.id)},set:{ on in
                                if on { ids.insert(c.id) } else { ids.remove(c.id) }
                            })) {
                                Text("\(stamp(c.startMS)) – \(stamp(c.endMS))").monospacedDigit()
                            }.toggleStyle(.checkbox).disabled(!ids.contains(c.id) && ids.count >= 8)
                            Spacer()
                            Button { if d.playback == c.id { d.stopPlayback() } else { d.play(c.id) } }
                                label: { Label(d.playback == c.id ? "停止" : "试听",
                                               systemImage:d.playback == c.id ? "stop.circle" : "play.circle") }
                        }.padding(.vertical,3)
                    }.frame(height:170).clipShape(RoundedRectangle(cornerRadius:10))
                    Toggle("所选录音中只有我在说话",isOn:$confirmed).toggleStyle(.checkbox)
                    HStack {
                        Text("已选 \(ids.count) 段，约 \(chosen.reduce(0){ $0+$1.endMS-$1.startMS }/1000) 秒")
                            .foregroundStyle(.secondary)
                        Spacer()
                        if d.voiceBusy { ProgressView().controlSize(.small) }
                        Button(d.voiceInfo == nil ? "启用自动标记" : "保存新样本") {
                            let parts = chosen
                            Task { if await d.setVoice(from:s,clips:parts) { dismiss() } }
                        }.buttonStyle(.borderedProminent)
                            .disabled(!confirmed || ids.isEmpty || !d.canEnrollCurrent)
                    }
                } else {
                    Text("请先在腕记列表中选择一场已收齐、原声还在的录音。")
                }
            } else {
                Text("自动标记可能有误。说话很短、多人同时发言或相似度不明确时，可能显示「未确定」。手动纠正不会改变声音样本。")
                    .fixedSize(horizontal:false,vertical:true)
            }
            if !d.voiceNotice.isEmpty { Text(d.voiceNotice).font(.callout).foregroundStyle(.secondary) }
            DisclosureGroup("本机模型和许可") {
                Text("pyannote Community-1 · WeSpeaker · BUT Speech@FIT · Fluid Inference 的 Core ML 转换版，CC BY 4.0。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                Button("查看随附说明") {
                    if let url = Bundle.main.url(forResource:"VoiceModels",withExtension:nil) {
                        NSWorkspace.shared.activateFileViewerSelecting([url.appendingPathComponent("NOTICE.md")])
                    }
                }.controlSize(.small)
            }.font(.callout)
        }
        .padding(22).frame(width:510)
        .interactiveDismissDisabled(d.voiceBusy)
        .onDisappear { d.stopPlayback() }
        .onChange(of:ids) { _,_ in confirmed = false }
        .onChange(of:d.current?.id) { _,_ in ids.removeAll(); confirmed = false; d.stopPlayback() }
        .alert("删除这台 Mac 的声音样本？",isPresented:$confirmRemoval) {
            Button("取消",role:.cancel) {}
            Button("删除并停止自动标记",role:.destructive) {
                Task { await d.forgetVoice(); if d.voiceInfo == nil { dismiss() } }
            }
        } message: { Text("以后停止自动区分说话人。已有标签、转写和原声的保存期限保持不变。") }
    }
}
