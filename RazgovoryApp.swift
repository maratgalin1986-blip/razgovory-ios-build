import AVFoundation
import Combine
import SwiftUI

@main
struct RazgovoryApp: App {
    var body: some Scene { WindowGroup { RecorderScreen() } }
}

struct ArchiveEntry: Identifiable, Codable, Equatable {
    let id: UUID
    let created: Date
    var keep = false
}

enum ArchivePolicy {
    static func expired(_ item: ArchiveEntry, now: Date, enabled: Bool, active: UUID?) -> Bool {
        guard enabled, !item.keep, item.id != active else { return false }
        let calendar = Calendar(identifier: .gregorian)
        guard let due = calendar.date(byAdding: .year, value: 1, to: item.created) else { return false }
        return now >= due
    }
}

struct LocalArchive {
    let root: URL
    private let fm = FileManager.default
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]

    init() throws {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        root = base.appendingPathComponent("LocalConversationArchive", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try excludeFromBackup(root)
    }

    private func excludeFromBackup(_ url: URL) throws {
        var item = url
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try item.setResourceValues(flags)
    }

    func directory(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    func audio(_ id: UUID) -> URL { directory(id).appendingPathComponent("recording.m4a") }

    func insert(_ entry: ArchiveEntry) throws {
        let folder = directory(entry.id)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false,
                               attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        try excludeFromBackup(folder)
        try write(entry)
    }

    func write(_ entry: ArchiveEntry) throws {
        let url = directory(entry.id).appendingPathComponent("info.json")
        try JSONEncoder().encode(entry).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try excludeFromBackup(url)
    }

    func transcript(_ id: UUID) throws -> [SpeechPart]? {
        let url = directory(id).appendingPathComponent("transcript.json")
        guard fm.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode([SpeechPart].self, from: Data(contentsOf: url))
    }

    func writeTranscript(_ parts: [SpeechPart], id: UUID) throws {
        let url = directory(id).appendingPathComponent("transcript.json")
        try JSONEncoder().encode(parts).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try excludeFromBackup(url)
    }

    func finishAudio(_ id: UUID) throws {
        let url = audio(id)
        try excludeFromBackup(url)
    }

    func entries() throws -> [ArchiveEntry] {
        let folders = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        return folders.compactMap { url in
            guard let id = UUID(uuidString: url.lastPathComponent),
                  id.uuidString == url.lastPathComponent,
                  let attrs = try? url.resourceValues(forKeys: keys),
                  attrs.isDirectory == true, attrs.isSymbolicLink == false,
                  let data = try? Data(contentsOf: url.appendingPathComponent("info.json")),
                  let entry = try? JSONDecoder().decode(ArchiveEntry.self, from: data),
                  entry.id == id else { return nil }
            return entry
        }.sorted { $0.created > $1.created }
    }

    func prune(enabled: Bool, active: UUID?, now: Date = Date()) throws {
        for entry in try entries() where ArchivePolicy.expired(entry, now: now, enabled: enabled, active: active) {
            let item = directory(entry.id)
            guard item.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL,
                  let attrs = try? item.resourceValues(forKeys: keys),
                  attrs.isDirectory == true, attrs.isSymbolicLink == false else { continue }
            try fm.removeItem(at: item)
        }
    }
}

@MainActor
final class Recorder: ObservableObject {
    @Published private(set) var status = "Запись выключена"
    @Published private(set) var recording = false
    @Published private(set) var requesting = false
    @Published private(set) var archiveMessage: String?
    @Published private(set) var entries: [ArchiveEntry] = []
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var activeID: UUID?
    private var playingID: UUID?
    private var indicator: Timer?
    private var archive: LocalArchive?
    @Published private(set) var progress: String?
    @Published private(set) var report: [SpeechPart]?
    @Published private(set) var reportDay: Date?
    private var analysisID: UUID?

    func finishDay(prune: Bool) async {
        guard analysisID == nil, progress == nil, !requesting else { return }
        if recording { stop() }
        stopPlayback()
        refresh(prune: prune)
        report = nil
        let now = Date()
        let today = entries.filter { Calendar.current.isDate($0.created, inSameDayAs: now) }.reversed()
        guard !today.isEmpty else { archiveMessage = "Сегодня пока нет записей."; return }
        guard #available(iOS 26.0, *) else {
            archiveMessage = "Для локальной расшифровки нужна iOS 26 или новее."
            return
        }
        progress = "Готовлю итоги на iPhone"
        defer { progress = nil; analysisID = nil }
        do {
            let data = try store()
            var all: [SpeechPart] = []
            for entry in today {
                analysisID = entry.id
                let parts: [SpeechPart]
                if let cached = try data.transcript(entry.id) { parts = cached }
                else {
                    parts = try await OfflineRussianSpeech.transcribe(data.audio(entry.id))
                    try data.writeTranscript(parts, id: entry.id)
                }
                let daySeconds = entry.created.timeIntervalSince(Calendar.current.startOfDay(for: now))
                all.append(contentsOf: parts.map { SpeechPart(timestamp: daySeconds + $0.timestamp, text: $0.text) })
            }
            report = all
            reportDay = now
        } catch {
            archiveMessage = error.localizedDescription
        }
    }

    private func store() throws -> LocalArchive {
        if let archive { return archive }
        let result = try LocalArchive()
        archive = result
        return result
    }

    func refresh(prune: Bool) {
        if player?.isPlaying != true { playingID = nil }
        guard progress == nil else { return }
        do {
            let data = try store()
            try data.prune(enabled: prune, active: activeID ?? playingID)
            entries = try data.entries().filter { $0.id != activeID }
            archiveMessage = nil
        } catch { archiveMessage = "Не удалось обновить архив." }
    }

    func keep(_ item: ArchiveEntry, prune: Bool) {
        do {
            var updated = item
            updated.keep.toggle()
            try store().write(updated)
            refresh(prune: prune)
        } catch { archiveMessage = "Изменение не сохранено." }
    }

    func play(_ item: ArchiveEntry) {
        guard !recording else { return }
        do {
            player?.stop()
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback)
            try audio.setActive(true)
            let next = try AVAudioPlayer(contentsOf: store().audio(item.id))
            guard next.play() else { throw CocoaError(.fileReadUnknown) }
            player = next
            playingID = item.id
        } catch { archiveMessage = "Не удалось открыть аудио." }
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playingID = nil
        if !recording { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }

    func start(prune: Bool) async {
        guard !recording, !requesting, progress == nil else { return }
        requesting = true
        defer { requesting = false }
        guard await AVAudioApplication.requestRecordPermission() else {
            status = "Нет доступа к микрофону. Проверьте настройки iPhone."
            return
        }
        stopPlayback()
        refresh(prune: prune)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default)
            try session.setActive(true)
            let item = ArchiveEntry(id: UUID(), created: Date())
            let data = try store()
            try data.insert(item)
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 24000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48000
            ]
            let active = try AVAudioRecorder(url: data.audio(item.id), settings: settings)
            guard active.prepareToRecord() else { throw CocoaError(.fileWriteUnknown) }
            try data.finishAudio(item.id)
            guard active.record() else { throw CocoaError(.fileWriteUnknown) }
            activeID = item.id
            recorder = active
            recording = true
            status = "Запись идёт"
            indicator = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.recording, self.recorder?.isRecording != true else { return }
                    self.stop(interrupted: true)
                }
            }
        } catch {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            status = "Не удалось начать запись"
        }
    }

    func stop(interrupted: Bool = false) {
        guard let current = recorder else { return }
        indicator?.invalidate()
        indicator = nil
        current.stop()
        recorder = nil
        if let id = activeID { try? store().finishAudio(id) }
        activeID = nil
        recording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        status = interrupted ? "Запись прервана. Нажмите «Начать», чтобы продолжить." : "Запись сохранена на iPhone"
        refresh(prune: false)
    }

    func handleInterruption(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
        stop(interrupted: true)
    }
}

struct RecorderScreen: View {
    @StateObject private var model = Recorder()
    @AppStorage("removeUnpinnedAfterOneYear") private var prune = true
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            List {
                Section("Диктофон") {
                    Text(model.status).font(.headline)
                    if model.recording {
                        Button("Остановить") { model.stop() }.tint(.red)
                    } else {
                        Button("Начать запись") { Task { await model.start(prune: prune) } }
                            .disabled(model.requesting)
                    }
                }
                Section("Итоги дня") {
                    Button("Завершить день и собрать итоги") {
                        Task { await model.finishDay(prune: prune) }
                    }.disabled(model.progress != nil)
                    if let progress = model.progress { ProgressView(progress) }
                    if let report = model.report, let day = model.reportDay {
                        if report.isEmpty { Text("Распознаваемая речь не обнаружена.") }
                        else {
                            Text("Фрагменты нужно сверить. Говорящий не определяется; приложение не додумывает ответы.")
                                .font(.footnote).foregroundStyle(.secondary)
                            ForEach(ConversationReview.cues(from: report)) { cue in
                                let clock = Calendar.current.startOfDay(for: day).addingTimeInterval(cue.part.timestamp)
                                VStack(alignment: .leading) {
                                    Text(clock.formatted(date: .omitted, time: .shortened) + " · " + cue.labels.joined(separator: " · "))
                                        .font(.caption)
                                    Text(cue.part.text)
                                }
                            }
                            DisclosureGroup("Полная расшифровка") {
                                ForEach(report) { part in
                                    let clock = Calendar.current.startOfDay(for: day).addingTimeInterval(part.timestamp)
                                    Text(clock.formatted(date: .omitted, time: .shortened) + "  " + part.text)
                                }
                            }
                        }
                    }
                }
                Section("Архив на iPhone") {
                    Toggle("Удалять незакреплённое через год", isOn: $prune)
                    Text("Удаление проверяется при следующем открытии. Отметьте важные записи, чтобы сохранить их.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let message = model.archiveMessage { Text(message).foregroundStyle(.red) }
                    ForEach(model.entries) { item in
                        VStack(alignment: .leading) {
                            Text(item.created.formatted(date: .abbreviated, time: .shortened))
                            Button("Прослушать") { model.play(item) }.disabled(model.recording)
                            Button(item.keep ? "Снять отметку" : "Хранить бессрочно") {
                                model.keep(item, prune: false)
                            }
                        }.buttonStyle(.borderless)
                    }
                    Button("Остановить воспроизведение") { model.stopPlayback() }
                }
            }
            .navigationTitle("Личный диктофон")
        }
        .onAppear { model.refresh(prune: prune) }
        .onChange(of: scenePhase) { _, state in
            if state == .active { model.refresh(prune: prune) }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) {
            model.handleInterruption($0)
        }
    }
}