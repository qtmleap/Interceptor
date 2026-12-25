//
//  HomeView.swift
//  Interceptor
//
//  Created by devonly on 2025/08/16.
//  Copyright © 2025 QuantumLeap. All rights reserved.
//

import CoreData
import Mudmouth
import SwiftData
import SwiftUI
import SwiftyLogger

struct HomeView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \RecordGroup.host, order: .forward) private var groups: [RecordGroup]
    @State private var isPresented: Bool = false

    var body: some View {
        List(content: {
            ForEach(groups, content: { group in
                NavigationLink(destination: {
                    RecordsView(group: group)
                }, label: {
                    HStack(content: {
                        Label(title: {
                            HStack(content: {
                                Text(group.host)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer()
                                Text(group.records.count, format: .number)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            })
                        }, icon: {
                            Image(systemName: "folder.fill")
                        })
                    })
                })
                .isDetailLink(false)
            })
        })
        .listStyle(.plain)
        .overlay {
            if groups.isEmpty {
                ContentUnavailableView("EMPTY_REQUESTS_TITLE", systemImage: "tray",
                                       description: Text("EMPTY_REQUESTS_DESCRIPTION"))
            }
        }
        .navigationTitle(Text("TITLE_HOME"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(content: {
            ToolbarItem(placement: .topBarLeading, content: {
                Button(action: {
                    isPresented.toggle()
                }, label: {
                    Image(systemName: "trash.fill")
                })
                .accessibilityLabel(Text("LABEL_CLEAR_REQUESTS"))
                .disabled(groups.isEmpty)
                .confirmationDialog(NSLocalizedString("LABEL_CLEAR_REQUESTS", comment: ""), isPresented: $isPresented, titleVisibility: .visible, actions: {
                    Button(role: .destructive, action: {
                        // 全削除
                        withAnimation(.spring) {
                            do {
                                try modelContext.delete(model: RecordGroup.self)
                                try modelContext.save()
                            } catch {
                                modelContext.rollback()
                                SwiftyLogger.error("Failed to delete records: \(error)")
                            }
                        }
                    }, label: {
                        Text("LABEL_CLEAR")
                    })
                }, message: {
                    Text("LABEL_CLEAR_REQUESTS_DESC")
                })
            })
        })
    }
}

#Preview {
    HomeView()
}
