//
//  RestLiveActivityWidget.swift
//  PulseCueWidgets
//
//  The rest timer's Live Activity: Lock Screen and Dynamic Island.
//
//  The time left is the system's own countdown (`Text(timerInterval:)` and
//  `ProgressView(timerInterval:)`), so it keeps running with the app
//  suspended and stops at 0:00 — it never goes negative. The app sends an
//  update only when the rest itself changes.
//
//  −15 / +15 / 終了 are `LiveActivityIntent` buttons (performed by the app,
//  which checks them against the rest shown now). They are shown only while
//  the rest is running: not once it ended, and not once its deadline passed
//  (`isStale`) with the app unable to say so yet.
//

import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// PulseCue's rest colors (`AppTheme.restIce` / `restIceDeep` in the app).
private enum RestPalette {
    static let ice = Color(red: 0.560, green: 0.860, blue: 1.000)
    static let iceDeep = Color(red: 0.200, green: 0.520, blue: 0.860)
}

struct RestLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RestActivityAttributes.self) { context in
            RestLockScreenView(state: context.state, isStale: context.isStale,
                               target: RestActivityTarget(context.attributes))
                .activityBackgroundTint(.black)
                .activitySystemActionForegroundColor(RestPalette.ice)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    RestRing(state: context.state, lineWidth: 5, ticks: true)
                        .frame(width: 52, height: 52)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    RestTimeText(state: context.state)
                        .font(.system(size: 34, weight: .semibold, design: .rounded))
                        .frame(maxWidth: 120, alignment: .trailing)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 10) {
                        RestCaption(state: context.state)
                        if Self.isRunning(context.state, isStale: context.isStale) {
                            RestControls(target: RestActivityTarget(context.attributes))
                        }
                    }
                }
            } compactLeading: {
                RestRing(state: context.state, lineWidth: 2.5, ticks: false)
                    .frame(width: 18, height: 18)
            } compactTrailing: {
                RestTimeText(state: context.state)
                    .font(.system(.footnote, design: .rounded).weight(.semibold))
                    .frame(maxWidth: 46)
            } minimal: {
                RestRing(state: context.state, lineWidth: 2.5, ticks: false)
                    .frame(width: 18, height: 18)
            }
            .keylineTint(RestPalette.ice)
        }
    }

    static func isRunning(_ state: RestActivityAttributes.ContentState, isStale: Bool) -> Bool {
        !state.isEnded && !isStale
    }
}

/// −15秒, +15秒 and 終了. 終了 stands apart, with its word, so it is not hit
/// for an adjustment.
private struct RestControls: View {
    let target: RestActivityTarget

    var body: some View {
        HStack(spacing: 8) {
            Button(intent: AdjustRestIntent(target: target, seconds: -RestActivityCommand.adjustmentSeconds)) {
                Text(verbatim: "−15秒")
                    .frame(minWidth: 52, minHeight: 34)
            }
            .accessibilityLabel(Text("休憩を15秒短縮"))
            Button(intent: AdjustRestIntent(target: target, seconds: RestActivityCommand.adjustmentSeconds)) {
                Text(verbatim: "+15秒")
                    .frame(minWidth: 52, minHeight: 34)
            }
            .accessibilityLabel(Text("休憩を15秒延長"))
            Spacer(minLength: 12)
            Button(intent: EndRestIntent(target: target)) {
                Label("終了", systemImage: "forward.end.fill")
                    .labelStyle(.titleAndIcon)
                    .frame(minWidth: 76, minHeight: 34)
            }
            .tint(.white)
            .accessibilityLabel(Text("休憩を終了"))
        }
        .font(.system(.subheadline, design: .rounded).weight(.semibold))
        .monospacedDigit()
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .tint(RestPalette.ice)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
}

/// The time left, counted down by the system; "0:00" once the rest is over.
private struct RestTimeText: View {
    let state: RestActivityAttributes.ContentState

    var body: some View {
        Group {
            if state.isEnded {
                Text(verbatim: "0:00")
            } else {
                Text(timerInterval: state.startedAt...state.deadline, countsDown: true)
            }
        }
        .monospacedDigit()
        .multilineTextAlignment(.trailing)
        .foregroundStyle(RestPalette.ice)
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }
}

/// A ring the system empties as the rest runs down, on a 60-tick dial.
private struct RestRing: View {
    let state: RestActivityAttributes.ContentState
    let lineWidth: CGFloat
    let ticks: Bool

    var body: some View {
        ZStack {
            if ticks { RestDial() }
            if state.isEnded {
                // Over: an empty ring, as the countdown leaves it.
                Circle().stroke(RestPalette.ice.opacity(0.18), lineWidth: lineWidth)
            } else {
                ProgressView(timerInterval: state.startedAt...state.deadline, countsDown: true) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
                .progressViewStyle(.circular)
                .tint(RestPalette.ice)
                // The system ring shrinks back counterclockwise. Mirrored, the
                // used part grows clockwise from twelve instead, like the
                // app's clock. Only the ring: it carries no text.
                .scaleEffect(x: -1, y: 1)
            }
        }
        .accessibilityHidden(true)
    }
}

/// 60 static ticks, every fifth one longer, like the app's rest clock.
private struct RestDial: View {
    var body: some View {
        GeometryReader { proxy in
            let size = min(proxy.size.width, proxy.size.height)
            ZStack {
                ForEach(0..<60, id: \.self) { index in
                    Capsule()
                        .fill(RestPalette.ice.opacity(index % 5 == 0 ? 0.55 : 0.22))
                        .frame(width: 1, height: index % 5 == 0 ? size * 0.09 : size * 0.05)
                        .offset(y: -size / 2 + size * 0.05)
                        .rotationEffect(.degrees(Double(index) * 6))
                }
            }
            .frame(width: size, height: size)
        }
    }
}

private struct RestCaption: View {
    let state: RestActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: state.isEnded ? "checkmark.circle.fill" : "timer")
                .foregroundStyle(RestPalette.ice)
            Text(state.isEnded ? "休憩終了" : "休憩中")
                .foregroundStyle(.white)
            if !state.exerciseTitle.isEmpty {
                Text(state.exerciseTitle)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .font(.subheadline.weight(.medium))
    }
}

private struct RestLockScreenView: View {
    let state: RestActivityAttributes.ContentState
    let isStale: Bool
    let target: RestActivityTarget

    var body: some View {
        VStack(spacing: 12) {
            summary
            if RestLiveActivityWidget.isRunning(state, isStale: isStale) {
                RestControls(target: target)
            }
        }
        .padding(16)
    }

    private var summary: some View {
        HStack(spacing: 16) {
            RestRing(state: state, lineWidth: 6, ticks: true)
                .frame(width: 64, height: 64)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: "PulseCue")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(RestPalette.ice.opacity(0.8))
                Label(state.isEnded ? "休憩終了" : "休憩中",
                      systemImage: state.isEnded ? "checkmark.circle.fill" : "timer")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if !state.exerciseTitle.isEmpty {
                    Text(state.exerciseTitle)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 4)
            RestTimeText(state: state)
                .font(.system(size: 40, weight: .semibold, design: .rounded))
                .frame(minWidth: 96, maxWidth: 130, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: Text {
        let title = state.exerciseTitle.isEmpty ? Text(verbatim: "") : Text(verbatim: "、\(state.exerciseTitle)")
        if state.isEnded || isStale {
            return Text("PulseCue 休憩終了") + title
        }
        return Text("PulseCue 休憩中") + title + Text("、残り ")
            + Text(timerInterval: state.startedAt...state.deadline, countsDown: true)
    }
}
