import Foundation

// An app extension's executable starts in Foundation's NSExtensionMain, which loads the principal class its Info.plist
// names. SwiftPM has no app extension product, so the build script wraps this executable in the .appex.
@_silgen_name("NSExtensionMain")
func NSExtensionMain(_ argc: Int32, _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32

#if os(iOS)
exit(NSExtensionMain(CommandLine.argc, CommandLine.unsafeArgv))
#endif
