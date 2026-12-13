import SwiftUI

struct AppearanceSettingsView: View {
    @Environment(ThemePreferences.self) private var themePreferences
    @AppStorage("home.listenerName") private var listenerName = ""

    var body: some View {
        @Bindable var themePreferences = themePreferences

        ThemedList {
            Section {
                SettingsMenuPicker(
                    label: Text("appearance_theme_title"),
                    options: ThemeMode.allCases,
                    selection: $themePreferences.themeMode
                ) { Text($0.title) }
                .accessibilityIdentifier("settings.appearance.theme")
            }

            Section {
                HStack(spacing: 12) {
                    Text("appearance_greeting_name")
                    Spacer(minLength: 12)
                    TextField("appearance_greeting_name_placeholder", text: $listenerName)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .accessibilityIdentifier("settings.appearance.greetingName")
                }
            }
        }
        .settingsPage(.appearance)
    }
}

#Preview {
    let preferences = ThemePreferences(defaults: UserDefaults(suiteName: "preview.appearance")!)
    NavigationStack {
        AppearanceSettingsView()
    }
    .environment(preferences)
    .airmedyTheme(preferences.themeMode)
}
