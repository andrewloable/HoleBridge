//go:build windows

package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"time"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/eventlog"
	"golang.org/x/sys/windows/svc/mgr"
)

// The Windows service commands register themselves here, as the other commands do. serviceHost is set here, and hostCmd
// reads it when the host command runs, so the order in which the files of this package are initialized does not matter.
// Only serviceHostCmd asks whether the Service Control Manager started this process.
func init() {
	commands["service-install"] = serviceInstall
	commands["service-uninstall"] = serviceUninstall
	serviceHost = serviceHostCmd
}

// serviceName is the name the service is registered under. There is one HoleBridge service per machine. It is also the
// name of the Event Log source that serviceInstall registers.
const serviceName = "HoleBridge"

// eventID is the event ID of every entry that the service writes to the Event Log.
const eventID = 1

// serviceStopWait bounds how long service-uninstall waits for a running service to stop.
const serviceStopWait = 30 * time.Second

// serviceHandler is the svc.Handler that runs holebridge host when the Service Control Manager starts it. It is a thin
// adapter over serveHost (winsvc.go): run is the host, which serveHost runs until a Stop or Shutdown request.
type serviceHandler struct {
	run func(ctx context.Context) error
}

// Execute implements svc.Handler by calling serveHost. It forwards each change request from r as a serviceRequest
// (see serviceCmdOf), reports each state as an svc.Status on changes (see svcStatusOf), and returns serveHost's exit
// code.
func (h serviceHandler) Execute(args []string, r <-chan svc.ChangeRequest, changes chan<- svc.Status) (svcSpecificEC bool, exitCode uint32) {
	requests := make(chan serviceRequest)
	done := make(chan struct{}) // closed when Execute returns, so the forwarder below ends too
	defer close(done)
	go func() {
		for {
			select {
			case c := <-r:
				req, ok := serviceCmdOf(c.Cmd)
				if !ok {
					continue
				}
				select {
				case requests <- req:
				case <-done:
					return
				}
			case <-done:
				return
			}
		}
	}()
	return serveHost(h.run, requests, func(s serviceState) { changes <- svcStatusOf(s) })
}

// serviceCmdOf maps a change request from the Service Control Manager to the portable request that serveHost takes.
// ok is false for requests the host does not act on, such as pause.
func serviceCmdOf(c svc.Cmd) (req serviceRequest, ok bool) {
	switch c {
	case svc.Interrogate:
		return requestInterrogate, true
	case svc.Stop:
		return requestStop, true
	case svc.Shutdown:
		return requestShutdown, true
	}
	return 0, false
}

// svcStatusOf maps a state that serveHost reports to the svc.Status the Service Control Manager is told. A running
// service accepts stop and shutdown requests.
func svcStatusOf(s serviceState) svc.Status {
	switch s {
	case stateStartPending:
		return svc.Status{State: svc.StartPending}
	case stateRunning:
		return svc.Status{State: svc.Running, Accepts: svc.AcceptStop | svc.AcceptShutdown}
	case stateStopPending:
		return svc.Status{State: svc.StopPending}
	}
	return svc.Status{State: svc.Stopped}
}

// serviceHostCmd is holebridge host on Windows. When the Service Control Manager started this process, it runs the host
// under the service handler, so that a Stop or Shutdown request from the Service Control Manager stops the host. Its log
// lines and the error it stops with go to the Event Log (see serviceEnv). Otherwise it runs the plain host, as on the
// other systems.
func serviceHostCmd(args []string, env Env, configDir string) error {
	if isService, err := svc.IsWindowsService(); err != nil || !isService {
		return hostWith(defaultHostRunner{})(args, env, configDir)
	}
	// The service has no console, so the host's log lines go to the Event Log. Without a log the service still runs,
	// with its output discarded.
	var events *eventlog.Log
	if el, err := eventlog.Open(serviceName); err == nil {
		events = el
		defer el.Close()
	}
	var sink io.Writer = io.Discard
	if events != nil {
		sink = eventWriter(func(line string) { _ = events.Info(eventID, line) })
	}
	env = serviceEnv(env, sink)
	return svc.Run(serviceName, serviceHandler{run: func(ctx context.Context) error {
		// The host command takes its context from hostContext. Here that is the context the service handler stops,
		// not the signal context, and the variable is put back when the host has stopped. This calls hostWith, not
		// hostCmd, which would call serviceHost again.
		prev := hostContext
		hostContext = func() (context.Context, context.CancelFunc) { return ctx, func() {} }
		defer func() { hostContext = prev }()
		err := hostWith(defaultHostRunner{})(args, env, configDir)
		if err != nil && events != nil {
			_ = events.Error(eventID, err.Error()) // the reason the host stopped with
		}
		return err
	}})
}

// serviceInstall is holebridge service-install. It registers this holebridge with the Service Control Manager under a
// fixed service name, to run holebridge host with the config directory of this command at boot. It has the Command
// signature so that the IMPL task can register it in the command table.
func serviceInstall(args []string, env Env, configDir string) error {
	words, _, err := splitFlags(args)
	if err != nil {
		return err
	}
	if len(words) != 0 {
		return usage("service-install takes no arguments")
	}
	dir, err := requireDir(configDir, env)
	if err != nil {
		return err
	}
	// The service starts under the Local System account, whose working directory is not this one, so the directory is
	// made absolute before it goes into the command line.
	if dir, err = filepath.Abs(dir); err != nil {
		return err
	}
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	m, err := mgr.Connect()
	if err != nil {
		return scmError(err)
	}
	defer m.Disconnect()
	if s, err := m.OpenService(serviceName); err == nil {
		s.Close()
		return fmt.Errorf("service %s is already installed: run service-uninstall first", serviceName)
	}
	// The command line is passed to CreateService as it is. mgr.CreateService would quote the executable again.
	name, err := windows.UTF16PtrFromString(serviceName)
	if err != nil {
		return err
	}
	cmdline, err := windows.UTF16PtrFromString(serviceCommandLine(exe, dir))
	if err != nil {
		return err
	}
	h, err := windows.CreateService(m.Handle, name, name, windows.SERVICE_ALL_ACCESS,
		windows.SERVICE_WIN32_OWN_PROCESS, windows.SERVICE_AUTO_START, windows.SERVICE_ERROR_NORMAL,
		cmdline, nil, nil, nil, nil, nil)
	if err != nil {
		return scmError(err)
	}
	windows.CloseServiceHandle(h)
	// The Event Log source lets the service write its log lines to the Event Log. The service works without it, so a
	// failure to register the source is a warning and not an error.
	if err := eventlog.InstallAsEventCreate(serviceName, eventlog.Error|eventlog.Warning|eventlog.Info); err != nil {
		fmt.Fprintf(env.Stderr, "warning: could not register the Event Log source %s, so the service's log lines will not reach the Event Log: %v\n",
			serviceName, err)
	}
	fmt.Fprintf(env.Stdout, "installed the %s service, which starts at boot. Start it now with: sc start %s\n",
		serviceName, serviceName)
	return nil
}

// serviceUninstall is holebridge service-uninstall. It stops the service if it runs, waits for it to stop, and removes
// the service that serviceInstall registered.
func serviceUninstall(args []string, env Env, configDir string) error {
	words, _, err := splitFlags(args)
	if err != nil {
		return err
	}
	if len(words) != 0 {
		return usage("service-uninstall takes no arguments")
	}
	m, err := mgr.Connect()
	if err != nil {
		return scmError(err)
	}
	defer m.Disconnect()
	s, err := m.OpenService(serviceName)
	if err != nil {
		if errors.Is(err, windows.ERROR_SERVICE_DOES_NOT_EXIST) {
			return fmt.Errorf("service %s is not installed", serviceName)
		}
		return scmError(err)
	}
	defer s.Close()
	if err := stopService(s); err != nil {
		return err
	}
	if err := s.Delete(); err != nil {
		return scmError(err)
	}
	// The Event Log source goes with the service. The service is gone either way, so a failure is not reported.
	_ = eventlog.Remove(serviceName)
	fmt.Fprintf(env.Stdout, "removed the %s service\n", serviceName)
	return nil
}

// stopService stops s when it is running and waits until it has stopped, for at most serviceStopWait.
func stopService(s *mgr.Service) error {
	st, err := s.Query()
	if err != nil {
		return err
	}
	if st.State != svc.Stopped && st.State != svc.StopPending {
		if st, err = s.Control(svc.Stop); err != nil {
			return err
		}
	}
	deadline := time.Now().Add(serviceStopWait)
	for st.State != svc.Stopped {
		if time.Now().After(deadline) {
			return fmt.Errorf("service %s did not stop within %s: run sc stop %s, wait for it to stop, then run service-uninstall again",
				serviceName, serviceStopWait, serviceName)
		}
		time.Sleep(250 * time.Millisecond)
		if st, err = s.Query(); err != nil {
			return err
		}
	}
	return nil
}

// scmError adds the fix to an access-denied error from the Service Control Manager, which needs administrator rights.
func scmError(err error) error {
	if errors.Is(err, windows.ERROR_ACCESS_DENIED) {
		return fmt.Errorf("the Service Control Manager refused access; run holebridge from a prompt opened as administrator: %w", err)
	}
	return err
}
