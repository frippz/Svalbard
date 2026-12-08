import SwiftUI

/// A placeholder until the first feature ticket; see docs/scope.md.
struct ContentView: View {
    var body: some View {
        Text(AppInfo.name)
            .font(.largeTitle)
            .padding(40)
            .accessibilityIdentifier("appName")
    }
}

#Preview {
    ContentView()
}
