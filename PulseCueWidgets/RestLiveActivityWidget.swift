//
//  RestLiveActivityWidget.swift
//  PulseCueWidgets
//
//  The rest timer's Live Activity: Lock Screen and Dynamic Island.
//
//  The time left is the system's own countdown (`Text(timerInterval:)` and
//  `ProgressView(timerInterval:)`), so it keeps running with the app
//  suspended and stops at 0:00 — it never goes negative. The app sends an
//  update only when the rest itself changes. No buttons yet: ±15 and 終了
//  need App Intents (PR-4).
//

import ActivityKit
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
            RestLockScreenView(state: context.state, isStale: context.isStale)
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
                    RestCaption(state: context.state)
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
                Circle().stroke(RestPalette.ice, lineWidth: lineWidth)
            } else {
                ProgressView(timerInterval: state.startedAt...state.deadline, countsDown: true) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
                .progressViewStyle(.circular)
                .tint(RestPalette.ice)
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

    var body: some View {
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
        .padding(16)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: Text {
        if state.isEnded || isStale {
            return Text("PulseCue 休憩終了")
        }
        return Text("PulseCue 休憩中、") + Text(timerInterval: state.startedAt...state.deadline, countsDown: true)
    }
}
