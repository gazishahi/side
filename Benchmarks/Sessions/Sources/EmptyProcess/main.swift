import Foundation

// The memory targets' baseline (docs/SIDE_RFC_SESSION_RESTORE.md, Measures): a Swift program that
// loads Foundation, as the keeper does, and waits. What macOS charges any such process, measured on
// the same machine and OS as the keeper, so the keeper's targets are what it adds above it.
_ = Date()
pause()
