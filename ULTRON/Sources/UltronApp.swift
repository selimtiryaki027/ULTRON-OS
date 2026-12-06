import SwiftUI

/// ULTRON — iOS uygulaması. Arayüz, uygulamanın içindeki web dosyalarıdır (WKWebView);
/// asıl iş MainViewController'da yapılır.
@main
struct UltronApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
                .ignoresSafeArea()
                .preferredColorScheme(.dark)
        }
    }
}

struct RootView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> MainViewController {
        return MainViewController()
    }

    func updateUIViewController(_ uiViewController: MainViewController, context: Context) {}
}
