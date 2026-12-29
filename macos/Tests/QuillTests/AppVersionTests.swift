import Testing

@testable import quill

@Test func versionSaysWhatTheAppCarries() {
    #expect(AppVersion.text(["CFBundleShortVersionString": "0.2.0", "CFBundleVersion": "40"]) == "0.2.0 (40)")
    #expect(AppVersion.text(nil) == "development build")
}
