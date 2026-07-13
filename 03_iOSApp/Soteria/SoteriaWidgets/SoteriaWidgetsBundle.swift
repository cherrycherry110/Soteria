//
//  SoteriaWidgetsBundle.swift
//  SoteriaWidgetsExtension
//
//  Widget-extension entry point. Only hosts the scan-session Live Activity;
//  there are no home-screen widgets (yet).
//

import WidgetKit
import SwiftUI

@main
struct SoteriaWidgetsBundle: WidgetBundle {
    var body: some Widget {
        BandLiveActivity()
    }
}
