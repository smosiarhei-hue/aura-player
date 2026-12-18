import LiquidMix
import SwiftUI

struct LiquidMixDiagnosticsView: View {
    @State private var runtime = LiquidMixRuntime.shared
    @State private var showDropInHelp = false

    var body: some View {
        List {
            Section {
                if let snap = runtime.storeSnapshot {
                    statusRow(for: snap)
                    ForEach(snap.models) { item in
                        HStack(spacing: 12) {
                            Image(systemName: item.isPresent ? "checkmark.circle.fill" : "arrow.down.circle")
                                .foregroundStyle(item.isPresent ? .green : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.kind.displayTitle)
                                    .font(.subheadline.weight(.medium))
                                HStack(spacing: 6) {
                                    Text(item.kind.rawValue)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                    if item.isPresent {
                                        Text(item.isFromFilesDropIn ? "Файлы iPhone" : "Кэш релиза")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                                    }
                                }
                            }
                            Spacer()
                            Text(ByteCountFormatter.string(
                                fromByteCount: item.isPresent ? item.actualBytes : item.kind.expectedByteSize,
                                countStyle: .file
                            ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }

                    if !snap.allReady {
                        Button {
                            runtime.ensureModelsDownloadedIfNeeded(userInitiated: true)
                        } label: {
                            Label("Скачать недостающие модели (~316 МБ)", systemImage: "icloud.and.arrow.down")
                        }
                    }

                    if snap.models.contains(where: { $0.isPresent && !$0.isFromFilesDropIn }) {
                        Button(role: .destructive) {
                            Task { await runtime.deleteDownloadedModels() }
                        } label: {
                            Label("Удалить загруженный кэш моделей", systemImage: "trash")
                        }
                    }
                } else {
                    ProgressView("Проверка моделей LiquidMix…")
                }
            } header: {
                Text("Нейросети LiquidMix (ONNX Runtime)")
            } footer: {
                Text("Модели автоматически загружаются с GitHub Release. Вы также можете положить собственные .onnx-файлы в приложение «Файлы» → «На этом iPhone» → Sonivo → LiquidMixModels.")
            }

            if let t = runtime.lastTelemetry {
                Section("Последний переход") {
                    LabeledContent("Стиль", value: t.style.displayName)
                    LabeledContent("Окно микса", value: "\(t.phraseBars) такт.")
                    LabeledContent("Источник кривых", value: t.source == .neural16Bar ? "LiquidMixNet v3 (16 каналов)" : "Базовый планировщик")
                    LabeledContent("Kim Vocal 2 MDX-Net", value: t.usedKimVocalStems ? "Использован" : "Выключен / ожидание модели")
                    if t.outgoingBpm > 0 || t.incomingBpm > 0 {
                        LabeledContent("BPM A → B", value: String(format: "%.1f → %.1f", t.outgoingBpm, t.incomingBpm))
                    }
                    LabeledContent("Гармония (Camelot)", value: "\(Int((t.harmonyScore * 100).rounded()))%")
                    LabeledContent("Смена трека (Handover)", value: "\(Int((t.handoverFraction * 100).rounded()))%")
                    LabeledContent("Длительность", value: String(format: "%.1f сек", t.transitionDurationSec))
                }
            }
        }
        .navigationTitle("Диагностика LiquidMix")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await runtime.refreshSnapshot()
        }
    }

    @ViewBuilder
    private func statusRow(for snap: LiquidMixStoreSnapshot) -> some View {
        switch snap.state {
        case .ready:
            Label("Все 4 модели готовы к работе", systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
        case .downloading(let currentModel, let completed, let total, let frac):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Загрузка: \(currentModel)")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text("\(completed)/\(total)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: frac)
            }
        case .failed(let error):
            Label("Ошибка загрузки: \(error)", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        case .notDownloaded:
            Label(
                snap.allCoreReady ? "Базовый нейропланировщик готов" : "Модели не загружены (используется DSP)",
                systemImage: "waveform.path.ecg"
            )
            .foregroundStyle(.secondary)
        }
    }
}
