import SwiftUI
import UIKit

private func displayedLiftPercent(_ value: Int) -> Int {
    let clamped = max(0, min(100, value))
    guard clamped > 0 else { return 0 }
    let rounded = Int((Double(clamped) / 5.0).rounded()) * 5
    return min(max(rounded, 5), 100)
}

// MARK: - Page Enum

enum ControlPage: Int, CaseIterable, Identifiable {
    case left = 0
    case both = 1
    case right = 2

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .left:  return "Left"
        case .both:  return "Both Sides"
        case .right: return "Right"
        }
    }
    var icon: String {
        switch self {
        case .left:  return "person.fill"
        case .both:  return "person.2.fill"
        case .right: return "person.fill"
        }
    }
}

// MARK: - Main Control View

struct BedControlView: View {
    @EnvironmentObject var ble: BLEManager
    @AppStorage("lastControlPage") private var lastControlPageRawValue = ControlPage.right.rawValue
    @State private var selectedPage: ControlPage = .right
    @State private var showSettings = false
    @State private var bothHead: Double = 0
    @State private var bothFoot: Double = 0
    @State private var bothHeadChanged = false
    @State private var bothFootChanged = false
    @State private var bothPositionChanged = false
    @State private var bothPositionTask: Task<Void, Never>?
    @State private var isTrackingTouch = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Page indicator
                pageIndicator

                if ble.foundationControlsLocked || ble.isReturningToFlatForRecalibration {
                    foundationRecoveryBanner
                }

                if !ble.activeMotionTitle.isEmpty {
                    activeMotionBanner
                }

                // Swipeable pages
                TabView(selection: $selectedPage) {
                    singleSidePage(label: ble.leftSideName, side: .right,
                                   firmness: ble.bedStatus.rightFirmness,
                                   headPos: ble.bedStatus.rightHeadPosition,
                                   footPos: ble.bedStatus.rightFootPosition,
                                   isPumping: ble.bedStatus.rightPumping)
                        .tag(ControlPage.left)

                    bothSidesPage
                        .tag(ControlPage.both)

                    singleSidePage(label: ble.rightSideName, side: .left,
                                   firmness: ble.bedStatus.leftFirmness,
                                   headPos: ble.bedStatus.leftHeadPosition,
                                   footPos: ble.bedStatus.leftFootPosition,
                                   isPumping: ble.bedStatus.leftPumping)
                        .tag(ControlPage.right)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .animation(.easeInOut(duration: 0.25), value: selectedPage)
            }
            .navigationTitle(ble.bedNavigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsSheet()
                    .environmentObject(ble)
            }
            .onAppear {
                selectedPage = ControlPage(rawValue: lastControlPageRawValue) ?? .right
                ble.reconnectForVisibleControlScreen()
                Task {
                    await ble.refreshStatus()
                }
            }
            .onChange(of: selectedPage) { _, newPage in
                lastControlPageRawValue = newPage.rawValue
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !isTrackingTouch {
                            isTrackingTouch = true
                            ble.noteUserInteraction()
                        }
                    }
                    .onEnded { _ in
                        isTrackingTouch = false
                    }
            )
        }
    }

    // MARK: - Page Indicator

    private var pageIndicator: some View {
        HStack(spacing: 0) {
            ForEach(ControlPage.allCases) { page in
                Button {
                    withAnimation { selectedPage = page }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: page.icon)
                            .font(.caption)
                        Text(pageTitle(page))
                            .font(.caption2.weight(.medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(selectedPage == page ? Color.accentColor.opacity(0.12) : .clear,
                                in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .foregroundStyle(selectedPage == page ? .primary : .secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    private var activeMotionBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.path.ecg")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.green)
                Text(ble.activeMotionTitle)
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }

            Text(ble.activeMotionDetail)
                .font(.caption)
                .foregroundStyle(.secondary)

            ProgressView(value: ble.activeMotionProgress)
                .tint(.green)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.green.opacity(0.08))
    }

    private var foundationRecoveryBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(ble.foundationRecoveryTitle)
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }

            Text(ble.foundationRecoveryMessage)
                .font(.caption)
                .foregroundStyle(.secondary)

            Button {
                Task {
                    await ble.returnBedToFlatForRecalibration()
                }
            } label: {
                HStack {
                    if ble.isReturningToFlatForRecalibration {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "bed.double.fill")
                    }
                    Text(ble.isReturningToFlatForRecalibration ? "Returning To Flat…" : "Return To Flat")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(.orange, in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .disabled(ble.isReturningToFlatForRecalibration)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.orange.opacity(0.1))
    }

    // MARK: - Page Title

    private func pageTitle(_ page: ControlPage) -> String {
        switch page {
        case .left:  return ble.leftSideName
        case .both:  return "Both Sides"
        case .right: return ble.rightSideName
        }
    }

    // MARK: - Single Side Page

    private func singleSidePage(label: String, side: BedSide,
                                 firmness: Int, headPos: Int, footPos: Int,
                                 isPumping: Bool) -> some View {
        ScrollView {
            VStack(spacing: 16) {
                if isPumping {
                    pumpingBadge
                }

                SideControlView(label: label, side: side,
                                firmness: firmness, headPos: headPos, footPos: footPos,
                                isPumping: isPumping)

                if ble.bedType.usesSplitHeadLayout {
                    presetsSection(side: side)
                        .disabled(ble.foundationControlsLocked)
                        .opacity(ble.foundationControlsLocked ? 0.55 : 1)
                }
            }
            .padding(20)
        }
    }

    // MARK: - Both Sides Page

    private var bothSidesPage: some View {
        ScrollView {
            VStack(spacing: 16) {
                // Side status cards
                HStack(spacing: 12) {
                    sideStatusCard(label: ble.leftSideName,
                                   firmness: ble.bedStatus.rightFirmness,
                                   headPos: ble.bedStatus.rightHeadPosition,
                                   footPos: ble.bedStatus.rightFootPosition,
                                   isPumping: ble.bedStatus.rightPumping)
                    sideStatusCard(label: ble.rightSideName,
                                   firmness: ble.bedStatus.leftFirmness,
                                   headPos: ble.bedStatus.leftHeadPosition,
                                   footPos: ble.bedStatus.leftFootPosition,
                                   isPumping: ble.bedStatus.leftPumping)
                }

                bothSidesQuickLiftControls

                bothSidesNudgeControls

                presetsSection(side: nil)
                    .disabled(ble.foundationControlsLocked)
                    .opacity(ble.foundationControlsLocked ? 0.55 : 1)
            }
            .padding(20)
        }
        .onAppear {
            bothHead = Double(max(ble.bedStatus.leftHeadPosition, ble.bedStatus.rightHeadPosition))
            bothFoot = Double(max(ble.bedStatus.leftFootPosition, ble.bedStatus.rightFootPosition))
        }
        .onChange(of: ble.bedStatus) { _, newStatus in
            if !bothPositionChanged {
                bothHead = Double(max(newStatus.leftHeadPosition, newStatus.rightHeadPosition))
                bothFoot = Double(max(newStatus.leftFootPosition, newStatus.rightFootPosition))
            }
        }
    }

    private var bothSidesQuickLiftControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sync Bed Positions")
                .font(.headline)

            VStack(spacing: 8) {
                HStack {
                    Label("Head", systemImage: "arrow.up.circle")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text("\(displayedLiftPercent(Int(bothHead)))%")
                        .font(.system(.title, design: .rounded, weight: .bold))
                        .foregroundStyle(.purple)
                }
                Slider(value: $bothHead, in: 0...100, step: 1) { editing in
                    if !editing {
                        bothHeadChanged = true
                        bothPositionChanged = bothHeadChanged || bothFootChanged
                    }
                }
                .tint(.purple)
            }
            .padding(14)
            .background(.purple.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))

            VStack(spacing: 8) {
                HStack {
                    Label("Foot", systemImage: "arrow.down.circle")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text("\(displayedLiftPercent(Int(bothFoot)))%")
                        .font(.system(.title, design: .rounded, weight: .bold))
                        .foregroundStyle(.indigo)
                }
                Slider(value: $bothFoot, in: 0...100, step: 1) { editing in
                    if !editing {
                        bothFootChanged = true
                        bothPositionChanged = bothHeadChanged || bothFootChanged
                    }
                }
                .tint(.indigo)
            }
            .padding(14)
            .background(.indigo.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))

            if bothPositionTask != nil {
                Button {
                    bothPositionTask?.cancel()
                    bothPositionTask = nil
                    Task {
                        await ble.cancelCurrentAction()
                        syncBothPositionEditorsToStatus()
                    }
                } label: {
                    RunningCancelLabel(title: "Cancel Move")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(.red, in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            } else if bothPositionChanged {
                HStack(spacing: 10) {
                    Button {
                        syncBothPositionEditorsToStatus()
                    } label: {
                        Text("Cancel")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(.secondary.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)

                    Button {
                        let targetHead = Int(bothHead)
                        let targetFoot = Int(bothFoot)
                        let currentLeftHead = ble.bedStatus.leftHeadPosition
                        let currentRightHead = ble.bedStatus.rightHeadPosition
                        let currentSharedFoot = max(ble.bedStatus.leftFootPosition, ble.bedStatus.rightFootPosition)
                        let leftHeadTarget = bothHeadChanged ? targetHead : currentLeftHead
                        let rightHeadTarget = bothHeadChanged ? targetHead : currentRightHead
                        let footTarget = bothFootChanged ? targetFoot : currentSharedFoot
                        bothPositionChanged = false
                        bothHeadChanged = false
                        bothFootChanged = false
                        bothPositionTask = Task {
                            await ble.setPositionBoth(leftHead: leftHeadTarget, leftFoot: footTarget,
                                                      rightHead: rightHeadTarget, rightFoot: footTarget)
                            await MainActor.run {
                                bothPositionTask = nil
                                syncBothPositionEditorsToStatus()
                            }
                        }
                    } label: {
                        Text("Set Bed Position")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(.purple, in: RoundedRectangle(cornerRadius: 10))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(ble.isMoving)
                }
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 14))
        .disabled(ble.foundationControlsLocked)
        .opacity(ble.foundationControlsLocked ? 0.55 : 1)
    }

    private func syncBothPositionEditorsToStatus() {
        bothHead = Double(max(ble.bedStatus.leftHeadPosition, ble.bedStatus.rightHeadPosition))
        bothFoot = Double(max(ble.bedStatus.leftFootPosition, ble.bedStatus.rightFootPosition))
        bothHeadChanged = false
        bothFootChanged = false
        bothPositionChanged = false
    }

    private var bothSidesNudgeControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Manual Lift Controls")
                .font(.headline)

            if ble.bedType == .standard {
                nudgeCard(title: "Head", accent: .purple) {
                    await ble.startNudge(side: .left, direction: .up)
                } onDown: {
                    await ble.startNudge(side: .left, direction: .down)
                }
            }

            nudgeCard(title: "Foot", accent: .indigo) {
                await ble.startFootNudge(direction: .up)
            } onDown: {
                await ble.startFootNudge(direction: .down)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 14))
        .disabled(ble.foundationControlsLocked)
        .opacity(ble.foundationControlsLocked ? 0.55 : 1)
    }

    private func nudgeCard(title: String, accent: Color,
                           onUp: @escaping () async -> Void,
                           onDown: @escaping () async -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.subheadline.weight(.semibold))

            HStack(spacing: 10) {
                HoldButton(label: "Up", icon: "chevron.up", prominent: true) {
                    await onUp()
                } onRelease: {
                    await ble.stopNudge()
                }

                HoldButton(label: "Down", icon: "chevron.down", prominent: true) {
                    await onDown()
                } onRelease: {
                    await ble.stopNudge()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private func sideStatusCard(label: String, firmness: Int, headPos: Int, footPos: Int,
                                 isPumping: Bool) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }
            HStack {
                Text("Sleep #")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(firmness)")
                    .font(.system(.title3, design: .rounded, weight: .bold))
                    .foregroundStyle(.blue)
            }
            HStack {
                Text("Head")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(displayedLiftPercent(headPos))%")
                    .font(.system(.title3, design: .rounded, weight: .bold))
                    .foregroundStyle(.purple)
            }
            HStack {
                Text("Foot")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(displayedLiftPercent(footPos))%")
                    .font(.system(.title3, design: .rounded, weight: .bold))
                    .foregroundStyle(.indigo)
            }
            if isPumping {
                HStack {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.caption2)
                    Text("Adjusting…")
                        .font(.caption2)
                }
                .foregroundStyle(.orange)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Pumping Badge

    private var pumpingBadge: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.caption)
            Text("Adjusting…")
                .font(.caption)
            Spacer()
        }
        .foregroundStyle(.orange)
    }

    // MARK: - Presets Section

    private func presetsSection(side: BedSide?) -> some View {
        return VStack(alignment: .leading, spacing: 12) {
            Text("Quick Presets")
                .font(.headline)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 12) {
                ForEach(BedPreset.allCases) { preset in
                    PresetButton(preset: preset, side: side)
                }
            }

            if !ble.customPresets.isEmpty {
                Text("My Presets")
                    .font(.headline)
                    .padding(.top, 4)

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 12) {
                    ForEach(ble.customPresets) { cp in
                        CustomPresetButton(preset: cp, side: side)
                    }
                }
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: - Side Control (Single)

struct SideControlView: View {
    @EnvironmentObject var ble: BLEManager
    let label: String
    let side: BedSide

    let firmness: Int
    let headPos: Int
    let footPos: Int
    let isPumping: Bool

    @State private var editingFirmness: Double = 0
    @State private var firmnessChanged = false
    @State private var firmnessTask: Task<Void, Never>?

    private var currentFirmnessValue: Int {
        side == .left ? ble.bedStatus.leftFirmness : ble.bedStatus.rightFirmness
    }

    var body: some View {
        VStack(spacing: 16) {
            // Firmness
            VStack(spacing: 8) {
                HStack {
                    Label("Sleep Number", systemImage: "gauge.medium")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text("\(Int(editingFirmness))")
                        .font(.system(.title, design: .rounded, weight: .bold))
                        .foregroundStyle(.blue)
                        .contentTransition(.numericText())
                }
                VStack(spacing: 4) {
                    Slider(value: $editingFirmness, in: 5...100, step: 5) { editing in
                        if !editing { firmnessChanged = true }
                    }
                    .tint(.blue)
                    HStack {
                        Text("Soft").font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                        Text("Firm").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if firmnessTask != nil {
                    Button {
                        firmnessTask?.cancel()
                        firmnessTask = nil
                        firmnessChanged = false
                        editingFirmness = Double(currentFirmnessValue)
                        Task { await ble.cancelCurrentAction() }
                    } label: {
                        RunningCancelLabel(title: "Cancel Change")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(.red, in: RoundedRectangle(cornerRadius: 10))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                } else if firmnessChanged {
                    HStack(spacing: 10) {
                        Button {
                            firmnessChanged = false
                            editingFirmness = Double(currentFirmnessValue)
                        } label: {
                            Text("Cancel")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(.secondary.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)

                        Button {
                            let targetFirmness = Int(editingFirmness)
                            firmnessChanged = false
                            firmnessTask = Task {
                                await ble.setFirmness(side: side, value: targetFirmness)
                                await MainActor.run {
                                    firmnessTask = nil
                                    editingFirmness = Double(currentFirmnessValue)
                                }
                            }
                        } label: {
                            Text("Set Sleep Number")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(.blue, in: RoundedRectangle(cornerRadius: 10))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(14)
            .background(.blue.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))

            // Head (FlexTop only — per-side motor; standard uses shared slider on Both Sides)
            if ble.bedType.usesSplitHeadLayout {
                VStack(spacing: 8) {
                    HStack {
                        Label("Head Control", systemImage: "arrow.up.circle")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text("\(displayedLiftPercent(headPos))%")
                            .font(.system(.title, design: .rounded, weight: .bold))
                            .foregroundStyle(.purple)
                    }
                    HStack(spacing: 10) {
                        HoldButton(label: "Up", icon: "chevron.up", prominent: true) {
                            await ble.startNudge(side: side, direction: .up)
                        } onRelease: {
                            await ble.stopNudge()
                        }

                        HoldButton(label: "Down", icon: "chevron.down", prominent: true) {
                            await ble.startNudge(side: side, direction: .down)
                        } onRelease: {
                            await ble.stopNudge()
                        }
                    }
                }
                .padding(14)
                .background(.purple.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                .disabled(ble.foundationControlsLocked)
                .opacity(ble.foundationControlsLocked ? 0.55 : 1)

                if ble.bedType == .splitKing {
                    VStack(spacing: 8) {
                        HStack {
                            Label("Foot Control", systemImage: "arrow.down.circle")
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Text("\(displayedLiftPercent(footPos))%")
                                .font(.system(.title, design: .rounded, weight: .bold))
                                .foregroundStyle(.indigo)
                        }
                        HStack(spacing: 10) {
                            HoldButton(label: "Up", icon: "chevron.up", prominent: true) {
                                await ble.startFootNudge(side: side, direction: .up)
                            } onRelease: {
                                await ble.stopNudge()
                            }

                            HoldButton(label: "Down", icon: "chevron.down", prominent: true) {
                                await ble.startFootNudge(side: side, direction: .down)
                            } onRelease: {
                                await ble.stopNudge()
                            }
                        }
                    }
                    .padding(14)
                    .background(.indigo.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                    .disabled(ble.foundationControlsLocked)
                    .opacity(ble.foundationControlsLocked ? 0.55 : 1)
                }
            }
        }
        .onAppear {
            editingFirmness = Double(currentFirmnessValue)
        }
        .onChange(of: firmness) { _, newValue in
            if !firmnessChanged { editingFirmness = Double(newValue) }
        }
    }

}

// MARK: - Preset Button

struct PresetButton: View {
    @EnvironmentObject var ble: BLEManager
    let preset: BedPreset
    var side: BedSide?
    @State private var actionTask: Task<Void, Never>?

    var body: some View {
        Button {
            if let task = actionTask {
                task.cancel()
                actionTask = nil
                Task { await ble.cancelCurrentAction() }
            } else {
                actionTask = Task {
                    await ble.activatePreset(preset, side: side)
                    await MainActor.run {
                        actionTask = nil
                    }
                }
            }
        } label: {
            VStack(spacing: 8) {
                if actionTask != nil {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.white)
                        .frame(height: 28)
                    RunningDotsView()
                } else {
                    Image(systemName: preset.icon)
                        .font(.title2)
                        .frame(height: 28)
                }
                Text(preset.name)
                    .font(.caption.weight(.medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(actionTask != nil ? Color.red : Color(uiColor: .quaternarySystemFill), in: RoundedRectangle(cornerRadius: 10))
            .foregroundStyle(actionTask != nil ? .white : .primary)
        }
        .buttonStyle(.plain)
        .disabled((ble.isMoving && actionTask == nil) || ble.foundationControlsLocked)
    }
}

// MARK: - Custom Preset Button

struct CustomPresetButton: View {
    @EnvironmentObject var ble: BLEManager
    let preset: CustomPreset
    var side: BedSide? = nil
    @State private var actionTask: Task<Void, Never>?

    var body: some View {
        Button {
            if let task = actionTask {
                task.cancel()
                actionTask = nil
                Task { await ble.cancelCurrentAction() }
            } else {
                actionTask = Task {
                    await ble.applyCustomPreset(preset, side: side)
                    await MainActor.run {
                        actionTask = nil
                    }
                }
            }
        } label: {
            VStack(spacing: 8) {
                if actionTask != nil {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.white)
                        .frame(height: 28)
                    RunningDotsView()
                } else {
                    Image(systemName: preset.icon)
                        .font(.title2)
                        .frame(height: 28)
                }
                Text(preset.name)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(actionTask != nil ? Color.red : Color(uiColor: .quaternarySystemFill), in: RoundedRectangle(cornerRadius: 10))
            .foregroundStyle(actionTask != nil ? .white : .primary)
        }
        .buttonStyle(.plain)
        .disabled((ble.isMoving && actionTask == nil) || ble.foundationControlsLocked)
    }
}

struct RunningDotsView: View {
    @State private var activeIndex = 0

    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(Color.white)
                    .frame(width: 5, height: 5)
                    .opacity(activeIndex == index ? 1.0 : 0.3)
            }
        }
        .frame(height: 8)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                activeIndex = (activeIndex + 1) % 3
            }
        }
    }
}

struct RunningCancelLabel: View {
    let title: String

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "xmark.circle.fill")
                Text(title)
                    .font(.subheadline.weight(.semibold))
            }
            RunningDotsView()
        }
    }
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

enum KnownCommandTransport {
    case requestResponse
    case writeOnly
}

struct KnownBedCommand: Identifiable {
    let id: String
    let label: String
    let command: String
    let side: String
    let defaultDescription: String
    let transport: KnownCommandTransport
    let buildFrame: (UInt16) -> Data

    var expectsResponse: Bool {
        transport == .requestResponse
    }

    static func allCommands() -> [KnownBedCommand] {
        [
            KnownBedCommand(
                id: "pump-force-idle-both",
                label: "Pump Force Idle",
                command: "0x02/2",
                side: "both",
                defaultDescription: "Stops pump-side activity immediately.",
                transport: .writeOnly,
                buildFrame: { MCRFrame.forceIdle(bedAddr: $0) }
            ),
            KnownBedCommand(
                id: "foundation-force-idle-both",
                label: "Foundation Force Idle",
                command: "0x42/2",
                side: "both",
                defaultDescription: "Stops foundation motion immediately.",
                transport: .writeOnly,
                buildFrame: { MCRFrame.foundationForceIdle(bedAddr: $0) }
            ),
            KnownBedCommand(
                id: "read-pump-status-both",
                label: "Read Pump Status",
                command: "0x02/18",
                side: "both",
                defaultDescription: "Reads pump status and current firmness-related values.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.readPumpStatus(bedAddr: $0) }
            ),
            KnownBedCommand(
                id: "read-foundation-status-left",
                label: "Read Foundation Status",
                command: "0x42/18",
                side: "l",
                defaultDescription: "Reads left-side foundation status / keepalive response.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.foundationStatusKeepalive(bedAddr: $0, side: MCR.sideLeft) }
            ),
            KnownBedCommand(
                id: "read-foundation-status-right",
                label: "Read Foundation Status",
                command: "0x42/18",
                side: "r",
                defaultDescription: "Reads right-side foundation status / keepalive response.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.foundationStatusKeepalive(bedAddr: $0, side: MCR.sideRight) }
            ),
            KnownBedCommand(
                id: "motor-start-left",
                label: "Motor Start",
                command: "0x42/25 [01 01 ff]",
                side: "l",
                defaultDescription: "Starts left-side foundation motor. Needs a target frame and keepalive polling to sustain motion.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.motorStart(bedAddr: $0, side: MCR.sideLeft) }
            ),
            KnownBedCommand(
                id: "motor-start-right",
                label: "Motor Start",
                command: "0x42/25 [01 01 ff]",
                side: "r",
                defaultDescription: "Starts right-side foundation motor. Needs a target frame and keepalive polling to sustain motion.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.motorStart(bedAddr: $0, side: MCR.sideRight) }
            ),
            KnownBedCommand(
                id: "head-up-left",
                label: "Head Target Up",
                command: "0x42/17 [64 00 ff…]",
                side: "l",
                defaultDescription: "Sets left head target to full raise.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.setPositionTarget(bedAddr: $0, side: MCR.sideLeft, head: 0x64) }
            ),
            KnownBedCommand(
                id: "head-down-left",
                label: "Head Target Down",
                command: "0x42/17 [00 00 ff…]",
                side: "l",
                defaultDescription: "Sets left head target to flat.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.setPositionTarget(bedAddr: $0, side: MCR.sideLeft, head: 0x00) }
            ),
            KnownBedCommand(
                id: "head-up-right",
                label: "Head Target Up",
                command: "0x42/17 [64 00 ff…]",
                side: "r",
                defaultDescription: "Sets right head target to full raise.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.setPositionTarget(bedAddr: $0, side: MCR.sideRight, head: 0x64) }
            ),
            KnownBedCommand(
                id: "head-down-right",
                label: "Head Target Down",
                command: "0x42/17 [00 00 ff…]",
                side: "r",
                defaultDescription: "Sets right head target to flat.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.setPositionTarget(bedAddr: $0, side: MCR.sideRight, head: 0x00) }
            ),
            KnownBedCommand(
                id: "foot-up-shared",
                label: "Foot Target Up",
                command: "0x42/17 [ff ff 64 00 ff…]",
                side: "both",
                defaultDescription: "Raises the shared foot section on shared-foot beds.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.setFootTarget(bedAddr: $0, side: MCR.sideLeft, foot: 0x64) }
            ),
            KnownBedCommand(
                id: "foot-down-shared",
                label: "Foot Target Down",
                command: "0x42/17 [ff ff 00 00 ff…]",
                side: "both",
                defaultDescription: "Lowers the shared foot section on shared-foot beds.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.setFootTarget(bedAddr: $0, side: MCR.sideLeft, foot: 0x00) }
            ),
            KnownBedCommand(
                id: "preset-favorite-both",
                label: "Activate Favorite",
                command: "0x42/21 [01 00]",
                side: "both",
                defaultDescription: "Runs the Favorite preset on both sides.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.activatePreset(bedAddr: $0, side: MCR.sideBoth, preset: UInt8(BedPreset.favorite.rawValue)) }
            ),
            KnownBedCommand(
                id: "preset-read-both",
                label: "Activate Read",
                command: "0x42/21 [02 00]",
                side: "both",
                defaultDescription: "Runs the Read preset on both sides.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.activatePreset(bedAddr: $0, side: MCR.sideBoth, preset: UInt8(BedPreset.read.rawValue)) }
            ),
            KnownBedCommand(
                id: "preset-watchtv-both",
                label: "Activate Watch TV",
                command: "0x42/21 [03 00]",
                side: "both",
                defaultDescription: "Runs the Watch TV preset on both sides.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.activatePreset(bedAddr: $0, side: MCR.sideBoth, preset: UInt8(BedPreset.watchTV.rawValue)) }
            ),
            KnownBedCommand(
                id: "preset-flat-left",
                label: "Activate Flat",
                command: "0x42/21 [04 00]",
                side: "l",
                defaultDescription: "Runs the per-side Flat preset on the left side.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.activatePreset(bedAddr: $0, side: MCR.sideLeft, preset: UInt8(BedPreset.flat.rawValue)) }
            ),
            KnownBedCommand(
                id: "preset-flat-right",
                label: "Activate Flat",
                command: "0x42/21 [04 00]",
                side: "r",
                defaultDescription: "Runs the per-side Flat preset on the right side.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.activatePreset(bedAddr: $0, side: MCR.sideRight, preset: UInt8(BedPreset.flat.rawValue)) }
            ),
            KnownBedCommand(
                id: "preset-zerog-both",
                label: "Activate Zero G",
                command: "0x42/21 [05 00]",
                side: "both",
                defaultDescription: "Runs the Zero G preset on both sides.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.activatePreset(bedAddr: $0, side: MCR.sideBoth, preset: UInt8(BedPreset.zeroG.rawValue)) }
            ),
            KnownBedCommand(
                id: "preset-snore-left",
                label: "Activate Snore",
                command: "0x42/21 [06 00]",
                side: "l",
                defaultDescription: "Runs the per-side Snore preset on the left side.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.activatePreset(bedAddr: $0, side: MCR.sideLeft, preset: UInt8(BedPreset.snore.rawValue)) }
            ),
            KnownBedCommand(
                id: "preset-snore-right",
                label: "Activate Snore",
                command: "0x42/21 [06 00]",
                side: "r",
                defaultDescription: "Runs the per-side Snore preset on the right side.",
                transport: .requestResponse,
                buildFrame: { MCRFrame.activatePreset(bedAddr: $0, side: MCR.sideRight, preset: UInt8(BedPreset.snore.rawValue)) }
            ),
        ]
    }
}

struct CommandNoteEditorView: View {
    @EnvironmentObject var ble: BLEManager
    @Environment(\.dismiss) private var dismiss
    let command: KnownBedCommand
    @State private var noteText: String

    init(command: KnownBedCommand, initialText: String) {
        self.command = command
        _noteText = State(initialValue: initialText)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Text(command.label)
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(command.command)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                TextEditor(text: $noteText)
                    .padding(8)
                    .frame(minHeight: 220)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
            }
            .padding()
            .navigationTitle("Edit Description")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        ble.saveCommandNote(noteText, for: command.id)
                        dismiss()
                    }
                }
            }
        }
    }
}

struct KnownCommandsView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var editingCommand: KnownBedCommand?
    @State private var sendStatus: String = ""

    private let commands = KnownBedCommand.allCommands()

    private func noteText(for command: KnownBedCommand) -> String {
        ble.commandNoteText(for: command.id, fallback: command.defaultDescription)
    }

    private func copyTable() {
        var lines: [String] = []
        lines.append("| Label | Command | Side | Description |")
        lines.append("|---|---|---|---|")
        for command in commands {
            let note = noteText(for: command).replacingOccurrences(of: "|", with: "\\|")
            lines.append("| \(command.label) | \(command.command) | \(command.side) | \(note) |")
        }
        UIPasteboard.general.string = lines.joined(separator: "\n")
        sendStatus = "Copied \(commands.count) command rows to the clipboard"
    }

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("Label").frame(width: 150, alignment: .leading)
                    Text("Command").frame(width: 180, alignment: .leading)
                    Text("Side").frame(width: 52, alignment: .leading)
                    Text("Description").frame(width: 260, alignment: .leading)
                    Text("Action").frame(width: 72, alignment: .leading)
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(.thinMaterial)

                ForEach(commands) { command in
                    HStack(alignment: .top, spacing: 8) {
                        Text(command.label)
                            .frame(width: 150, alignment: .leading)
                        Text(command.command)
                            .font(.system(.caption, design: .monospaced))
                            .frame(width: 180, alignment: .leading)
                        Text(command.side)
                            .frame(width: 52, alignment: .leading)
                        Button {
                            editingCommand = command
                        } label: {
                            Text(noteText(for: command))
                                .frame(width: 260, alignment: .leading)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button("Send") {
                            Task {
                                sendStatus = await ble.sendKnownCommand(
                                    label: command.label,
                                    expectsResponse: command.expectsResponse,
                                    frameBuilder: command.buildFrame
                                )
                            }
                        }
                        .frame(width: 72, alignment: .leading)
                        .buttonStyle(.bordered)
                    }
                    .font(.footnote)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(.background)
                    Divider()
                }
            }
        }
        .navigationTitle("Known Commands")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Copy Table") {
                    copyTable()
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !sendStatus.isEmpty {
                Text(sendStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                    .background(.thinMaterial)
            }
        }
        .sheet(item: $editingCommand) { command in
            CommandNoteEditorView(command: command, initialText: noteText(for: command))
                .environmentObject(ble)
        }
    }
}

// MARK: - Settings Sheet

struct SettingsSheet: View {
    @EnvironmentObject var ble: BLEManager
    @Environment(\.dismiss) var dismiss
    @State private var bedName: String = ""
    @State private var leftName: String = ""
    @State private var rightName: String = ""
    @State private var shareInviteURL: URL?

    var body: some View {
        NavigationStack {
            Form {
                Section("Bed Name") {
                    TextField("Give your bed a name", text: $bedName)
                        .onSubmit { ble.savedBedDisplayName = bedName }
                }

                Section("Side Names") {
                    HStack {
                        Text("Left Side")
                        Spacer()
                        TextField("Left", text: $leftName)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 150)
                    }
                    HStack {
                        Text("Right Side")
                        Spacer()
                        TextField("Right", text: $rightName)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 150)
                    }
                }

                Section("Personal Preferences") {
                    Picker("Your Side", selection: $ble.preferredUserSide) {
                        Text("Left").tag(BedSide.left)
                        Text("Right").tag(BedSide.right)
                    }
                }

                Section("Bed Type") {
                    Picker("Type", selection: $ble.bedType) {
                        ForEach(BedType.allCases) { type in
                            Text(type.rawValue).tag(type)
                        }
                    }
                }

                Section("Preset Positions") {
                    ForEach(BedPreset.allCases) { preset in
                        NavigationLink {
                            PresetPositionEditor(preset: preset)
                                .environmentObject(ble)
                        } label: {
                            HStack {
                                Image(systemName: preset.icon)
                                    .foregroundStyle(.purple)
                                    .frame(width: 24)
                                Text(preset.name)
                                Spacer()
                                let pos = ble.positions(for: preset)
                                Text(ble.bedType == .standard ? "H\(pos.bothHead) F\(pos.foot)" : "H\(pos.leftHead)/\(pos.rightHead) F\(pos.foot)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("Connection") {
                    LabeledContent("BLE Name", value: ble.connectedBedName)
                    LabeledContent("MCR Address", value: String(format: "0x%04X", ble.bedAddress))
                }

                Section("Known Commands") {
                    NavigationLink {
                        KnownCommandsView()
                            .environmentObject(ble)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Command Table")
                            Text("Inspect known control commands, send them, edit notes, and copy the full table.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("iCloud Sharing") {
                    Toggle("Sync this bed via iCloud", isOn: Binding(
                        get: { ble.cloudSyncEnabled },
                        set: { ble.setCloudSyncEnabled($0) }
                    ))

                    LabeledContent("Sync Source", value: ble.cloudSyncModeText)
                    LabeledContent("Account", value: ble.cloudSyncAccountStatusText)
                    LabeledContent("Last Sync", value: ble.cloudSyncLastSyncText)

                    if !ble.cloudSyncLastWriter.isEmpty {
                        LabeledContent("Last Writer", value: ble.cloudSyncLastWriter)
                    }

                    Text(ble.cloudSyncModeDetailText)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if !ble.cloudSyncErrorText.isEmpty {
                        Text(ble.cloudSyncErrorText)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    Button("Invite Another Apple ID") {
                        Task {
                            shareInviteURL = await ble.prepareCloudShareInviteURL()
                        }
                    }
                    .disabled(!ble.cloudSyncEnabled || ble.isCloudSyncing)
                }

                Section("Fine Tune Controls") {
                    ForEach(ble.availableCalibrationAxes) { axis in
                        NavigationLink {
                            MotionCalibrationView(axis: axis)
                                .environmentObject(ble)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(ble.calibrationLabel(for: axis))
                                Text(ble.calibrationSummary(for: axis))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if !ble.customPresets.isEmpty {
                    Section("My Presets") {
                        ForEach(ble.customPresets) { cp in
                            HStack {
                                Image(systemName: cp.icon)
                                    .foregroundStyle(.blue)
                                VStack(alignment: .leading) {
                                    Text(cp.name)
                                        .font(.body.weight(.medium))
                                    Text("L: SN\(cp.leftFirmness) H\(cp.leftHead) F\(cp.leftFoot)  R: SN\(cp.rightFirmness) H\(cp.rightHead) F\(cp.rightFoot)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .onDelete { indices in
                            ble.customPresets.remove(atOffsets: indices)
                        }
                    }
                }

                Section {
                    Button("Forget Bed", role: .destructive) {
                        ble.forgetBed()
                        dismiss()
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        ble.savedBedDisplayName = bedName
                        ble.leftSideName = leftName.isEmpty ? "Left" : leftName
                        ble.rightSideName = rightName.isEmpty ? "Right" : rightName
                        dismiss()
                    }
                }
            }
            .onAppear {
                bedName = ble.savedBedDisplayName
                leftName = ble.leftSideName
                rightName = ble.rightSideName
                Task { await ble.refreshCloudSyncAccountStatus() }
            }
            .onChange(of: ble.savedBedDisplayName) { _, newValue in
                bedName = newValue
            }
            .onChange(of: ble.leftSideName) { _, newValue in
                leftName = newValue
            }
            .onChange(of: ble.rightSideName) { _, newValue in
                rightName = newValue
            }
            .sheet(isPresented: Binding(
                get: { shareInviteURL != nil },
                set: { if !$0 { shareInviteURL = nil } }
            )) {
                if let shareInviteURL {
                    ActivityShareSheet(activityItems: [shareInviteURL])
                }
            }
        }
    }
}

struct MotionCalibrationView: View {
    @EnvironmentObject var ble: BLEManager
    let axis: MotionCalibrationAxis

    var body: some View {
        Form {
            Section {
                Text("Uses per-bed fine-tune tables for up and down movement. Each row is grouped by starting position bucket and stores pulse times for 1 through 5 units of correction.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("When a fine-tune pulse overshoots or undershoots, the app adjusts that entry by 50 ms and nudges neighboring entries to keep larger moves slower than smaller ones.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Current Table") {
                Text(ble.calibrationSummary(for: axis))
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
            }

            Section("Seed Defaults") {
                if ble.isCalibrating {
                    ProgressView(value: ble.calibrationProgress)
                    Text(ble.calibrationStatus.isEmpty ? "Calibrating..." : ble.calibrationStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    Button("Cancel Calibration", role: .destructive) {
                        Task { await ble.cancelMotionCalibration() }
                    }
                } else {
                    Button("Reset Tables To Defaults") {
                        ble.startMotionCalibration(for: axis)
                    }
                    .disabled(ble.connectionState != .connected)
                }
            }

            if !ble.calibrationLog.isEmpty {
                Section("Latest Run") {
                    Text(ble.calibrationLog)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        }
        .navigationTitle(ble.calibrationLabel(for: axis))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Hold Button (press-and-hold for continuous movement)

struct HoldButton: View {
    @EnvironmentObject var ble: BLEManager
    let label: String
    let icon: String
    var prominent: Bool = false
    let onPress: () async -> Void
    let onRelease: () async -> Void

    @State private var isPressed = false
    @State private var heartbeatTask: Task<Void, Never>?
    @State private var releaseTask: Task<Void, Never>?

    private func beginPress() {
        guard !isPressed else { return }
        isPressed = true
        ble.noteUserInteraction()
        releaseTask?.cancel()
        Task { @MainActor in
            ble.noteManualHoldHeartbeat()
            await onPress()
        }
        heartbeatTask?.cancel()
        heartbeatTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { break }
                await MainActor.run {
                    ble.noteManualHoldHeartbeat()
                }
            }
        }
    }

    private func endPress() {
        guard isPressed else { return }
        isPressed = false
        ble.noteUserInteraction()
        heartbeatTask?.cancel()
        heartbeatTask = nil
        releaseTask?.cancel()
        releaseTask = Task { @MainActor in
            ble.noteManualHoldHeartbeat()
            await onRelease()
        }
    }

    var body: some View {
        VStack(spacing: prominent ? 6 : 4) {
            Image(systemName: icon)
                .font(prominent ? .title3.weight(.semibold) : .caption.weight(.semibold))
            Text(label)
                .font(prominent ? .footnote.weight(.semibold) : .caption2)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, prominent ? 14 : 10)
            .padding(.vertical, prominent ? 10 : 6)
            .background(isPressed ? Color.accentColor.opacity(0.25) : Color.accentColor.opacity(0.1))
            .cornerRadius(8)
            .accessibilityLabel(label)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        beginPress()
                    }
                    .onEnded { _ in
                        endPress()
                    }
            )
            .onDisappear {
                endPress()
            }
    }
}

// MARK: - Preset Position Editor

struct PresetPositionEditor: View {
    @EnvironmentObject var ble: BLEManager
    let preset: BedPreset

    @State private var leftHead: Double = 0
    @State private var rightHead: Double = 0
    @State private var bothHead: Double = 0
    @State private var foot: Double = 0

    var body: some View {
        Form {
            if ble.bedType.usesSplitHeadLayout {
                Section(header: Label(ble.leftSideName, systemImage: "person.fill")) {
                    VStack(spacing: 4) {
                        HStack {
                            Text("Head")
                            Spacer()
                            Text("\(Int(leftHead))%")
                                .font(.system(.body, design: .rounded, weight: .semibold))
                                .foregroundStyle(.purple)
                        }
                        Slider(value: $leftHead, in: 0...100, step: 5)
                            .tint(.purple)
                    }
                }

                Section(header: Label(ble.rightSideName, systemImage: "person.fill")) {
                    VStack(spacing: 4) {
                        HStack {
                            Text("Head")
                            Spacer()
                            Text("\(Int(rightHead))%")
                                .font(.system(.body, design: .rounded, weight: .semibold))
                                .foregroundStyle(.purple)
                        }
                        Slider(value: $rightHead, in: 0...100, step: 5)
                            .tint(.purple)
                    }
                }
            }

            Section(header: Label(ble.bedType.usesSplitHeadLayout ? "Both Sides" : "Shared Foundation", systemImage: "person.2.fill")) {
                VStack(spacing: 4) {
                    HStack {
                        Text("Head")
                        Spacer()
                        Text("\(Int(bothHead))%")
                            .font(.system(.body, design: .rounded, weight: .semibold))
                            .foregroundStyle(.purple)
                    }
                    Slider(value: $bothHead, in: 0...100, step: 5)
                        .tint(.purple)
                }
            }

            Section("Foot (shared)") {
                VStack(spacing: 4) {
                    HStack {
                        Text("Foot")
                        Spacer()
                        Text("\(Int(foot))%")
                            .font(.system(.body, design: .rounded, weight: .semibold))
                            .foregroundStyle(.indigo)
                    }
                    Slider(value: $foot, in: 0...100, step: 5)
                        .tint(.indigo)
                }
            }

            Section {
                Button("Reset to Defaults") {
                    let (h, f) = preset.estimatedPosition
                    leftHead = Double(h)
                    rightHead = Double(h)
                    bothHead = Double(h)
                    foot = Double(f)
                    ble.resetPositions(for: preset)
                }
                .foregroundStyle(.red)
            }
        }
        .navigationTitle(preset.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            let pos = ble.positions(for: preset)
            leftHead = Double(pos.leftHead)
            rightHead = Double(pos.rightHead)
            bothHead = Double(pos.bothHead)
            foot = Double(pos.foot)
            if !ble.bedType.usesSplitHeadLayout {
                leftHead = Double(pos.bothHead)
                rightHead = Double(pos.bothHead)
            }
        }
        .onChange(of: leftHead) { _, _ in save() }
        .onChange(of: rightHead) { _, _ in save() }
        .onChange(of: bothHead) { _, _ in save() }
        .onChange(of: foot) { _, _ in save() }
    }

    private func save() {
        let normalizedLeftHead = ble.bedType.usesSplitHeadLayout ? Int(leftHead) : Int(bothHead)
        let normalizedRightHead = ble.bedType.usesSplitHeadLayout ? Int(rightHead) : Int(bothHead)

        let updated = PresetPositions(
            leftHead: normalizedLeftHead,
            rightHead: normalizedRightHead,
            bothHead: Int(bothHead),
            foot: Int(foot)
        )

        if updated == ble.defaultPositions(for: preset) {
            ble.resetPositions(for: preset)
        } else {
            ble.presetPositions[preset.name] = updated
        }
    }
}
