import AVFoundation
import Foundation
import Speech

struct SpeechPart: Codable, Identifiable {
    let timestamp: Double
    let text: String
    var id: String { "\(timestamp):\(text)" }
}

struct ReviewCue: Identifiable {
    let part: SpeechPart
    let labels: [String]
    var id: String { part.id }
}

enum ConversationReview {
    static func cues(from parts: [SpeechPart]) -> [ReviewCue] {
        parts.compactMap { part in
            let text = part.text.lowercased()
            func found(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
            let uncertain = found(#"\b(не\s+(обещ\w*|ответ\w*|подтверд\w*|договорил\w*)|если|возможно|может\s+быть|пока\s+нет)\b"#)
            var labels: [String] = []
            if found(#"\b(запрос\w*|попрос\w*|уточн\w*|жду|ждём|ждем)\b"#) { labels.append("Запрос или уточнение") }
            if !uncertain && found(#"\b(обещ\w*|договорил\w*|подтверд\w*)\b"#) {
                labels.append("Проверить возможную договорённость")
            }
            if found(#"\b(сегодня|завтра|послезавтра|понедельник\w*|вторник\w*|среду|четверг\w*|пятниц\w*|суббот\w*|воскресень\w*)\b|\d{1,2}[./]\d{1,2}"#) { labels.append("Упомянут срок") }
            if found(#"\b(цен\w*|ставк\w*|рубл\w*|тысяч\w*|ндс|сумм\w*)\b|₽"#) { labels.append("Упомянута цена") }
            if uncertain && !labels.isEmpty { labels.append("Есть оговорка или нет подтверждения") }
            return labels.isEmpty ? nil : ReviewCue(part: part, labels: labels)
        }
    }
}

enum OfflineRussianSpeech {
    enum Failure: LocalizedError {
        case noLocale
        var errorDescription: String? {
            "Офлайн-распознавание русского на этом устройстве пока недоступно. Запись сохранена, в облако она не отправлялась."
        }
    }

    @available(iOS 26.0, *)
    static func transcribe(_ file: URL) async throws -> [SpeechPart] {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ru-RU")) else {
            throw Failure.noLocale
        }
        let transcriber = DictationTranscriber(locale: locale, preset: .timeIndexedLongDictation)
        if let assets = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await assets.downloadAndInstall() // downloads language assets, not recording data
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let audio = try AVAudioFile(forReading: file)
        do {
            try await analyzer.start(inputAudioFile: audio, finishAfterFile: true)
            var parts: [SpeechPart] = []
            for try await result in transcriber.results {
                try Task.checkCancellation()
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                let seconds = result.range.start.seconds
                guard !text.isEmpty, seconds.isFinite, seconds >= 0 else { continue }
                parts.append(SpeechPart(timestamp: seconds, text: text))
            }
            return parts.sorted { $0.timestamp < $1.timestamp }
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }
}
