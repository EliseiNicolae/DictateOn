//
//  AISettingsView.swift
//  fluid
//
//  Extracted from ContentView.swift to reduce monolithic architecture.
//  Created: 2025-12-14
//

import SwiftUI

enum ModelSortOption: String, CaseIterable, Identifiable {
    case provider = "Provider"
    case accuracy = "Accuracy"
    case speed = "Speed"

    var id: String { self.rawValue }
}

enum SpeechProviderFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case nvidia = "NVIDIA"
    case apple = "Apple"
    case cohere = "Cohere"
    case openai = "OpenAI"
    case qwen = "Qwen"

    var id: String { self.rawValue }
    var displayName: String { self.rawValue }

    /// The provider this filter keeps. "All" keeps every provider.
    var provider: SettingsStore.SpeechModel.Provider? {
        switch self {
        case .all: return nil
        case .nvidia: return .nvidia
        case .apple: return .apple
        case .cohere: return .cohere
        case .openai: return .openai
        case .qwen: return .qwen
        }
    }
}
