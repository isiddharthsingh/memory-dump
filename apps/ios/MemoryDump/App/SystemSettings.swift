import UIKit

enum SystemSettings {
  @MainActor static func open() {
    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
  }
}
