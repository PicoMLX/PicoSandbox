import Darwin
import SandboxCore

// A disconnect during a VM socket write must not take down the service.
signal(SIGPIPE, SIG_IGN)
await SandboxSpike.runFromCommandLine()
