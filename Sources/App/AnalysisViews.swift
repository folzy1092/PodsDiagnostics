import SwiftUI

struct AnalysisSections: View {
    let result: PodsAnalysis
    let marks: [AudioManualMark]
    let parameters: AudioDetectorParameters
    @State private var channelIndex = 0
    @State private var low = false
    @Binding var hideNoise: Bool
    let saved: Bool
    var body: some View {
        if result.channels.indices.contains(channelIndex) {
            let channel = result.channels[channelIndex]
            Section("Что попало в запись") {
                Text("Файл: \(uiSeconds(result.duration)); \(Int(result.rate)) Гц. Калибровка: первые 5 с. Время ниже от начала файла.")
                if result.channels.count > 1 {
                    Picker("Канал записи", selection: $channelIndex) {
                        ForEach(result.channels.indices, id: \.self) { Text("Канал \($0 + 1)").tag($0) }
                    }
                }
                Text("Возможные импульсы: \(channel.candidates.count). Группы: \(channel.groups.count). Пропуски: \(result.gaps.count). Отсчетов с перегрузкой: \(channel.clippedSamples).")
                if let highest = channel.levels.max(by: { $0.peak < $1.peak }) {
                    Text("Максимальный пик: \(highest.peak, specifier: "%.1f") dBFS на \(uiSeconds(highest.time)). dBFS не означает громкость в ухе.")
                }
                WaveChart(channel: channel, result: result, marks: marks)
                Toggle("До 300 Гц", isOn: $low)
                SpectrumChart(columns: low ? channel.lowSpectrum : channel.spectrum,
                              maxHz: low ? result.lowMaxHz : result.maxHz, duration: result.duration)
            }
            Section("Что ты услышал") {
                if marks.isEmpty { Text("Ручных меток нет. Это не означает тишину.") }
                ForEach(marks) { mark in
                    let label = mark.kind == .noise ? "Помеха" : mark.kind == .click ? "Один щелчок" : "Серия"
                    let end = mark.end.map { " → " + uiSeconds($0) } ?? ""
                    let suffix = mark.incomplete ? " · неполная граница" : ""
                    Text(verbatim: "\(label) · \(uiSeconds(mark.start))\(end)\(suffix)")
                }
                Toggle("Не учитывать пики рядом с помехой", isOn: $hideNoise).disabled(saved)
                if let match = PodsSignal.matches(peaks: channel.candidates, marks: marks, duration: result.duration, hideNoise: hideNoise, gaps: result.gaps) {
                    Text("Совпавших меток: \(match.matchedMarks). Без совпадения: \(match.unmatchedMarks). В пропусках или за границами записи: \(match.excludedMarks). Пиков вне отметок: \(match.outsidePeaks). Рядом с касанием: \(match.nearTouch).")
                } else { Text("Сопоставление недоступно: нужна запись после калибровки и хотя бы одна метка звука.") }
            }
            Section("Что осталось неизвестным") {
                Text("Отсутствие импульсов на доступном входе не опровергает услышанный звук. Найденный пик мог быть касанием, речью или шорохом. Тест не определяет, какая деталь неисправна.")
                DisclosureGroup("Параметры алгоритма") {
                    let p = parameters
                    Text("Версия: \(p.version). Энергия первой разности в окнах \(p.windowSeconds * 1000, specifier: "%.0f") мс; фон \(p.baselineSeconds, specifier: "%.1f") с. Порог: максимум из \(p.thresholdDB, specifier: "%.0f") дБ и \(p.madScale, specifier: "%.0f") × MAD. Допуск совпадения около 0,5 с. Исходных пиков: \(channel.peaks.count).")
                    if !result.gaps.isEmpty {
                        ForEach(result.gaps.indices, id: \.self) { i in Text("Пропуск \(uiSeconds(result.gaps[i].start)) → \(uiSeconds(result.gaps[i].end))") }
                    }
                }
            }
        }
    }
}

private struct WaveChart: View {
    let channel: AudioChannelAnalysis, result: PodsAnalysis, marks: [AudioManualMark]
    var body: some View {
        VStack(alignment: .leading) {
            Text("Волновая форма").font(.headline)
            Canvas { ctx, size in
                let seconds = max(0.001, result.duration), mid = size.height / 2
                func x(_ t: Double) -> CGFloat { CGFloat(max(0, min(1, t / seconds))) * size.width }
                func y(_ sample: Double) -> CGFloat { mid * CGFloat(1 - max(-1, min(1, sample))) }
                ctx.fill(Path(CGRect(x: 0, y: 0, width: x(5), height: size.height)), with: .color(.gray.opacity(0.16)))
                var wave = Path(), peaks = Path(), clipping = Path()
                for w in channel.wave {
                    wave.move(to: CGPoint(x: x(w.time), y: y(w.high))); wave.addLine(to: CGPoint(x: x(w.time), y: y(w.low)))
                    if w.high >= 32767.0/32768 || w.low <= -1 {
                        clipping.move(to: CGPoint(x: x(w.time), y: 0)); clipping.addLine(to: CGPoint(x: x(w.time), y: 8))
                    }
                }
                ctx.stroke(wave, with: .color(.primary), lineWidth: 1)
                for t in channel.candidates { peaks.move(to: CGPoint(x: x(t), y: size.height - 8)); peaks.addLine(to: CGPoint(x: x(t), y: size.height)) }
                ctx.stroke(peaks, with: .color(.orange), lineWidth: 1.5)
                ctx.stroke(clipping, with: .color(.red), lineWidth: 2)
                for mark in marks {
                    let rect = CGRect(x: x(mark.start), y: 0, width: max(2, x(mark.end ?? mark.start)-x(mark.start)), height: mark.kind == .noise ? size.height : 5)
                    ctx.fill(Path(rect), with: .color(mark.kind == .noise ? .purple.opacity(0.3) : .blue))
                }
                for gap in result.gaps {
                    ctx.fill(Path(CGRect(x: x(gap.start), y: 0, width: max(2, x(gap.end)-x(gap.start)), height: size.height)), with: .color(.red.opacity(0.4)))
                }
            }.frame(height: 95)
            Text("0 → " + uiSeconds(result.duration) + " · амплитуда −1…1. Синие: ручные метки; оранжевые: кандидаты; красные: перегрузки или пропуски.").font(.caption)
        }
    }
}

private struct SpectrumChart: View {
    let columns: [AudioSpectrumColumn], maxHz: Double, duration: Double
    var body: some View {
        VStack(alignment: .leading) {
            Text("Спектрограмма").font(.headline)
            if let peak = peakBand {
                Text("Самая яркая полоса: около \(Int(peak.hz)) Гц, \(peak.db, specifier: "%.1f") dBFS на \(uiSeconds(peak.time)).").font(.caption)
            } else { Text("Нет отсчетов выше цифрового пола.").font(.caption) }
            Canvas(rendersAsynchronously: true) { ctx, size in
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))
                let span = max(0.001, duration)
                // Reduce to display columns by maximum, not by skipping short impulses.
                let nx = max(1, min(Int(size.width), 180)), ny = max(1, min(Int(size.height), 70))
                var cells = Array(repeating: Float(-120), count: nx * ny)
                for col in columns {
                    let x = min(nx-1, max(0, Int(col.time / span * Double(nx))))
                    for (i,d) in col.db.enumerated() {
                        let y = min(ny-1, i*ny/max(1,col.db.count))
                        cells[x*ny+y] = max(cells[x*ny+y], d)
                    }
                }
                let w = size.width/CGFloat(nx), h = size.height/CGFloat(ny)
                for x in 0..<nx {
                    for y in 0..<ny {
                        let scale = max(0, min(1, (Double(cells[x*ny+y])+120)/120))
                        guard scale > 0 else { continue }
                        let color = Color(white: scale)
                        ctx.fill(Path(CGRect(x: CGFloat(x)*w, y: size.height-CGFloat(y+1)*h, width: w+0.5, height: h+0.5)), with: .color(color))
                    }
                }
            }.frame(height: 135).accessibilityHidden(true)
            Text("X: 0 → " + uiSeconds(duration) + ". Y: 0 → \(Int(maxHz)) Гц снизу вверх. Черный −120 dBFS, белый 0 dBFS.").font(.caption)
        }
    }
    private var peakBand: (time: Double, hz: Double, db: Double)? {
        var best: (time: Double, hz: Double, db: Double)?
        for c in columns {
            for (i,b) in c.db.enumerated() where b > -120 {
                if best == nil || Double(b) > (best?.db ?? -120) {
                    best = (c.time, maxHz * Double(i)/Double(max(c.db.count-1, 1)), Double(b))
                }
            }
        }; return best
    }
}
