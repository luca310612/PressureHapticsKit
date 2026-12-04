# Local OpenMultitouchSupport wrapper

Copied from OpenMultitouchSupport 1.0.12, commit
`1a4aeff416773ae04bfce515f94b872cfa2c47ba`:
https://github.com/KrishKrosh/OpenMultitouchSupport

The Swift wrapper and upstream MIT license are vendored. The root
`Package.swift` defines the `PressureHapticsMultitouch` target and pins the
upstream Swift package to 1.0.12. Both wrappers use the XCFramework declared
by that package.

Local changes in `OMSManager.swift`:

- `observeTouchFrames` exposes synchronous input-thread delivery and captures
  monotonic arrival time before conversion. PressureHapticsKit can therefore
  coalesce frames without first creating the upstream unbounded AsyncStream.
- `startListening()` returns false when native listener creation returns nil.
  Checking the existing listener and installing the new one happen under one
  lock, and `stopListening()` removes the listener and clears it under one
  lock, so concurrent start/stop calls can no longer leak or remove a listener
  more than once.
- Lifecycle calls enter the main queue before locking because the native
  listener API dispatches to the main queue internally.
- The legacy stream keeps its newest frame, and a formatted wall timestamp is
  shared by all contacts within a frame.
- The Combine `Sendable` conformances come from the upstream Swift target.

PressureHapticsKit owns the bounded buffer, contact tracking, and freshness
checks. Its tests run with injected input and haptic implementations.
