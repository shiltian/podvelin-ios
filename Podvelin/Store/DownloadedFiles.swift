import Foundation

extension URL {
  /// Creates this directory when needed and leaves it out of backups, for files the app can
  /// download again.
  func createDirectoryExcludedFromBackup() throws {
    try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true)
    var directory = self
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try directory.setResourceValues(values)
  }
}
