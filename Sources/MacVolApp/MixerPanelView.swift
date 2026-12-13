import MacVolCore
import SwiftUI

struct MixerPanelView: View {
    @Bindable var model: MixerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if let message = model.statusMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if model.rows.isEmpty {
                Text("소리를 내고 있는 앱이 없습니다.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
            } else {
                ForEach(model.rows) { row in
                    MixerRowView(row: row, model: model)
                }
            }

            Divider()

            HStack {
                Text(model.tappedCount > 0 ? "\(model.tappedCount)개 앱 볼륨 조절 중" : "모든 앱 원음")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("종료") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.plain)
                    .font(.caption)
            }
        }
        .padding(14)
        .frame(width: 320)
    }

    private var header: some View {
        HStack {
            Text("앱 볼륨")
                .font(.headline)
            Spacer()
            Button {
                model.start()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.plain)
            .help("목록 새로고침")
        }
    }
}

private struct MixerRowView: View {
    let row: MixerRow
    let model: MixerModel

    var body: some View {
        HStack(spacing: 10) {
            iconView

            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                    .font(.callout)
                    .lineLimit(1)

                HStack(spacing: 8) {
                    Button {
                        model.setMuted(!row.setting.isMuted, for: row)
                    } label: {
                        Image(systemName: row.setting.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .frame(width: 16)
                    }
                    .buttonStyle(.plain)

                    Slider(
                        value: Binding(
                            get: { Double(row.setting.volume) },
                            set: { model.setVolume(Float($0), for: row) }
                        ),
                        in: 0...1
                    )
                    .disabled(row.setting.isMuted)

                    Text("\(Int((row.setting.volume * 100).rounded()))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 28, alignment: .trailing)

                    // 보정 배율. 탭 신호가 원래 들리던 음량보다 작은 앱(FaceTime 통화 등)에서 쓴다.
                    Menu {
                        ForEach(MixerModel.calibrationChoices, id: \.self) { choice in
                            Button("×\(Int(choice))") { model.setCalibration(choice, for: row) }
                        }
                    } label: {
                        Text("×\(Int(model.calibration(for: row)))")
                            .font(.caption2.monospacedDigit())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("탭한 소리가 원래보다 작게 들릴 때 올리세요")
                }
            }
        }
    }

    @ViewBuilder
    private var iconView: some View {
        if let icon = row.icon {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 28, height: 28)
        } else {
            Image(systemName: "app.dashed")
                .resizable()
                .frame(width: 24, height: 24)
                .foregroundStyle(.secondary)
        }
    }
}
