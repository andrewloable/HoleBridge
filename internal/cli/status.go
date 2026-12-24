package cli

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"text/tabwriter"

	"github.com/andrewloable/HoleBridge/internal/errs"
	"github.com/andrewloable/HoleBridge/internal/status"
)

// The status command registers itself here, as the other commands do.
func init() {
	commands["status"] = statusCmd
}

// statusCmd is holebridge status. It asks the control socket in the config directory for the
// snapshot of the running host or relay and prints it. With no socket answering it fails with
// HB-NOT-RUNNING.
func statusCmd(args []string, env Env, configDir string) error {
	words, _, err := splitFlags(args)
	if err != nil {
		return err
	}
	if len(words) != 0 {
		return usage("status takes no arguments")
	}
	dir, err := requireDir(configDir, env)
	if err != nil {
		return err
	}
	raw, err := status.Query(dir, "status")
	if errors.Is(err, status.ErrNotRunning) {
		return errs.E("HB-NOT-RUNNING", "", err)
	}
	if err != nil {
		return err
	}
	var st status.Status
	if err := json.Unmarshal(raw, &st); err != nil {
		return err
	}
	return printStatus(env.Stdout, st)
}

// printStatus prints the internet state, and that a relay is set when one is, then the services and the sessions. Each
// session is one row: its route, its streams and flows, and its bytes in and out as plain decimal numbers.
func printStatus(w io.Writer, st status.Status) error {
	fmt.Fprintln(w, internetLine(st.NAT))
	if st.Relay {
		fmt.Fprintln(w, "Relay: set")
	}
	if st.Identity != "" {
		fmt.Fprintln(w, "Server identity:", st.Identity)
	}
	fmt.Fprintln(w)
	if len(st.Services) == 0 {
		fmt.Fprintln(w, "Services: none")
	} else {
		t := tabwriter.NewWriter(w, 0, 0, 2, ' ', 0)
		fmt.Fprintln(t, "SERVICE\tKIND")
		for _, s := range st.Services {
			fmt.Fprintf(t, "%s\t%s\n", s.Name, s.Kind)
		}
		if err := t.Flush(); err != nil {
			return err
		}
	}
	fmt.Fprintln(w)
	if len(st.Sessions) == 0 {
		fmt.Fprintln(w, "Sessions: none")
		return nil
	}
	t := tabwriter.NewWriter(w, 0, 0, 2, ' ', 0)
	fmt.Fprintln(t, "KEY\tROUTE\tSTREAMS\tFLOWS\tBYTES IN\tBYTES OUT")
	for _, s := range st.Sessions {
		fmt.Fprintf(t, "%s\t%s\t%d\t%d\t%d\t%d\n", s.Key, s.Route, s.Streams, s.Flows, s.BytesIn, s.BytesOut)
	}
	return t.Flush()
}
