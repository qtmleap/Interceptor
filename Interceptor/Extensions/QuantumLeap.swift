//
//  QuantumLeap.swift
//  Interceptor
//
//  Copyright © 2025 QuantumLeap. All rights reserved.
//

import Mudmouth
import QuantumLeap
import SwiftUI
@_spi(Advanced) import SwiftUIIntrospect

@MainActor
extension QuantumLeap {
    static func ServiceList() -> some View {
        ServiceTokenLink()
    }

    static func VPNSettingList() -> some View {
        VPNSetting()
    }

    static func Certificate() -> some View {
        NavigationLink(destination: {
            CertificateView()
        }, label: {
            Label(systemName: "note.text", color: .indigo, title: {
                Text("TITLE_CERTIFICATE")
            })
        })
    }

    static func ServerList() -> some View {
        NavigationLink(destination: {
            ServerListView()
        }, label: {
            Label(systemName: "list.dash", color: .green, title: {
                Text("TITLE_SERVER_LIST")
            })
        })
    }

    static func Tools() -> some View {
        Section(content: {
            QuantumLeap.Certificate()
            QuantumLeap.ServerList()
            QuantumLeap.ServiceList()
        }, header: {
            Text("HEADER_TOOLS")
        })
    }
}

#Preview {
    NavigationView(content: {
        Form(content: {
            QuantumLeap.VPNSettingList()
            QuantumLeap.Certificate()
            QuantumLeap.ServerList()
            QuantumLeap.ServiceList()
        })
    })
    .environmentObject(Tuberose.default)
    .environment(Tuberose.default.mudmouth)
    .introspect(.navigationSplitView, on: .iOS(.v17...), customize: { controller in
        controller.preferredDisplayMode = .oneBesideSecondary
        controller.preferredSplitBehavior = .displace
        controller.presentsWithGesture = false
    })
}
