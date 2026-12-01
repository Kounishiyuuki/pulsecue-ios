//
//  PulseCueWidgetsBundle.swift
//  PulseCueWidgets
//
//  The extension's entry point. Live Activities only for now (#281).
//

import SwiftUI
import WidgetKit

@main
struct PulseCueWidgetsBundle: WidgetBundle {
    var body: some Widget {
        RestLiveActivityWidget()
    }
}
