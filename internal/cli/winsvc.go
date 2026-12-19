package cli

import (
	"context"
	"io"
	"strings"
)

// serviceHost, when it is not nil, runs holebridge host on Windows. winsvc_windows.go sets it. hostCmd reads it when the
// command runs, not when the package initializes, so no init order matters.
var serviceHost Command

// eventWriter is the io.Writer of the Windows Event Log. Each Write is one line: the logger of a host writes one record
// per Write, and the record is passed to the function without its trailing newline.
type eventWriter func(line string)

// Write passes p to the function as one line, without its trailing newline.
func (w eventWriter) Write(p []byte) (int, error) {
	w(strings.TrimSuffix(string(p), "\n"))
	return len(p), nil
}

// serviceEnv returns the Env that a host runs under as a Windows service. The service has no console, so standard
// output is discarded: the banner is printed there, and it holds the application key, which must never reach the Event
// Log. Standard error, where the host's logger writes, is events. Every other setting of env is kept.
func serviceEnv(env Env, events io.Writer) Env {
	env.Stdout = io.Discard
	env.Stderr = events
	return env
}

// serviceRequest is a control request from the Service Control Manager, in the portable form the handler core takes.
// The svc package is Windows-only, so the core does not use its svc.Cmd values; winsvc_windows.go maps them.
type serviceRequest int

const (
	requestInterrogate serviceRequest = iota + 1 // the Service Control Manager asks for the current state
	requestStop                                  // the Service Control Manager asks the service to stop
	requestShutdown                              // the system is shutting down
)

// serviceState is the portable form of a state the service reports to the Service Control Manager.
type serviceState int

const (
	stateStartPending serviceState = iota + 1
	stateRunning
	stateStopPending
)

// serveHost is the portable core of the Windows service handler. It reports stateStartPending, runs the host through
// run (in its own goroutine), and reports stateRunning. An Interrogate request reports the current state again and
// leaves the host running. A Stop or Shutdown request reports stateStopPending and cancels the context that run was
// given (which stops the host as an interrupt does). serveHost returns once run has returned, whether or not a request
// was made: a host that ends on its own ends the service. The result is (false, 0) when run returned nil, and
// (true, code) with a non-zero service specific code when run returned an error, whether before or after a request,
// so the Service Control Manager sees a failure and not a clean exit. Each state is passed to report.
func serveHost(run func(ctx context.Context) error, requests <-chan serviceRequest, report func(serviceState)) (svcSpecificEC bool, exitCode uint32) {
	report(stateStartPending)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1) // buffered, so the goroutine ends even when serveHost has returned
	go func() { done <- run(ctx) }()
	state := stateRunning
	report(state)
	stopping := false
	for {
		select {
		case req, ok := <-requests:
			if !ok {
				requests = nil // no more requests: wait for the host alone
				continue
			}
			switch req {
			case requestInterrogate:
				report(state)
			case requestStop, requestShutdown:
				if !stopping {
					stopping = true
					state = stateStopPending
					report(state)
					cancel()
				}
			}
		case err := <-done:
			if !stopping {
				report(stateStopPending)
			}
			if err != nil {
				return true, 1
			}
			return false, 0
		}
	}
}

// serviceCommandLine returns the command line the service is registered with: the executable, then --config, the
// config directory and host. The executable and the directory are quoted where the Windows command line rules need it.
// The directory is passed explicitly because the Service Control Manager starts the service under its own account,
// whose default config directory is not the one the installing user has.
func serviceCommandLine(exe, configDir string) string {
	return winArg(exe) + " --config " + winArg(configDir) + " host"
}

// winArg quotes s the way syscall.EscapeArg does, so that the Service Control Manager passes it to holebridge
// unchanged. syscall.EscapeArg is Windows-only, and this file is built on every platform, so the rules are written
// out here. The argument is wrapped in double quotes only when it has a space or a tab. Inside the quotes, or with no
// quotes at all, each double quote is escaped with a backslash, and each backslash that comes before a double quote
// is doubled. A backslash at the end of a quoted argument is doubled too, so that it does not escape the closing quote.
func winArg(s string) string {
	if s == "" {
		return `""`
	}
	quote := strings.ContainsAny(s, " \t")
	if !quote && !strings.ContainsAny(s, `"\`) {
		return s
	}
	var b strings.Builder
	if quote {
		b.WriteByte('"')
	}
	backslashes := 0
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c == '\\' {
			backslashes++
			continue
		}
		if c == '"' {
			b.WriteString(strings.Repeat(`\`, 2*backslashes+1))
		} else {
			b.WriteString(strings.Repeat(`\`, backslashes))
		}
		backslashes = 0
		b.WriteByte(c)
	}
	if quote {
		b.WriteString(strings.Repeat(`\`, 2*backslashes))
		b.WriteByte('"')
	} else {
		b.WriteString(strings.Repeat(`\`, backslashes))
	}
	return b.String()
}
