package cli

import (
	"fmt"
	"maps"
	"slices"
	"strconv"
	"strings"
	"text/tabwriter"
	"time"

	"github.com/andrewloable/HoleBridge/internal/config"
	"github.com/andrewloable/HoleBridge/internal/errs"
	"github.com/andrewloable/HoleBridge/internal/keys"
)

// The commands of the scoped keys (docs/designs/scoped-keys.md) register themselves here.
func init() {
	commands["key add"] = keyAdd
	commands["key show"] = keyShow
	commands["key ls"] = keyLs
	commands["key rm"] = keyRm
}

// keyAdd is holebridge key add <name> --services <a,b> [--strong] [--expires <duration>] [--pin]. It draws the key and an application key that is
// the key's own, so whoever gets it holds no part of the host key, and prints them as holebridge key prints the
// host key.
func keyAdd(args []string, env Env, configDir string) error {
	strong, rest := takeFlag(args, "--strong")
	pin, rest := takeFlag(rest, "--pin")
	words, opts, err := splitFlags(rest, "services", "expires")
	if err != nil {
		return err
	}
	if len(words) != 1 || opts["services"] == "" {
		return usage("key add wants a name and --services, such as: key add friends --services minecraft")
	}
	name := words[0]
	if !config.ValidServiceName(name) || name == config.MainKey {
		return usage("a key name is 1 to 32 characters: a-z, 0-9 and dash, starting with a letter or digit, and not main")
	}
	var expires time.Time
	if v, ok := opts["expires"]; ok {
		d, err := parseAge(v)
		if err != nil {
			return err
		}
		expires = env.Now().Add(d).UTC().Truncate(time.Second)
	}
	dir, c, err := loadKeys(configDir, env)
	if err != nil {
		return err
	}
	if _, ok := c.Keys[name]; ok {
		return errs.E("HB-KEY-EXISTS", nameOf(name), nil)
	}
	k := config.ScopedKey{Key: keys.Generate(), AppKey: keys.FormatAppKey(keys.NewAppKey()), Expires: expires}
	if strong {
		k.Key = keys.GenerateStrong()
	}
	if pin {
		k.PIN = keys.NewPIN()
	}
	for _, s := range strings.Split(opts["services"], ",") {
		if _, ok := c.Services[s]; !ok {
			return errs.E("HB-UNKNOWN-SERVICE", nameOf(s), nil)
		}
		if !slices.Contains(k.Services, s) {
			k.Services = append(k.Services, s)
		}
	}
	if c.Keys == nil {
		c.Keys = map[string]config.ScopedKey{}
	}
	c.Keys[name] = k
	if err := config.Save(dir, c); err != nil {
		return err
	}
	if err := printScoped(env, name, k); err != nil {
		return err
	}
	if pin {
		printPIN(env, k.PIN)
	}
	applyToHost(dir, env)
	return nil
}

// keyShow is holebridge key show <name>: the key, QR code and link of a scoped key again. The name main shows the
// host key.
func keyShow(args []string, env Env, configDir string) error {
	name, err := oneName(args, "key show")
	if err != nil {
		return err
	}
	dir, c, err := loadKeys(configDir, env)
	if err != nil {
		return err
	}
	if name == config.MainKey {
		return showKey(dir, env)
	}
	k, ok := c.Keys[name]
	if !ok {
		return errs.E("HB-UNKNOWN-KEY", nameOf(name), nil)
	}
	return printScoped(env, name, k)
}

// keyLs is holebridge key ls: one line per key, its name and the services it opens. It prints no key.
func keyLs(args []string, env Env, configDir string) error {
	if len(args) != 0 {
		return usage("key ls takes no arguments")
	}
	_, c, err := loadKeys(configDir, env)
	if err != nil {
		return err
	}
	w := tabwriter.NewWriter(env.Stdout, 0, 0, 2, ' ', 0)
	fmt.Fprintf(w, "%s\tevery service\n", config.MainKey)
	for _, name := range slices.Sorted(maps.Keys(c.Keys)) {
		fmt.Fprintf(w, "%s\t%s\n", name, scopeLine(c.Keys[name], env.Now()))
	}
	return w.Flush()
}

// keyRm is holebridge key rm <name>. A running host stops the key at once and closes its sessions.
func keyRm(args []string, env Env, configDir string) error {
	name, err := oneName(args, "key rm")
	if err != nil {
		return err
	}
	if name == config.MainKey {
		return usage("the host key cannot be removed; key --rotate replaces it")
	}
	dir, c, err := loadKeys(configDir, env)
	if err != nil {
		return err
	}
	if _, ok := c.Keys[name]; !ok {
		return errs.E("HB-UNKNOWN-KEY", nameOf(name), nil)
	}
	delete(c.Keys, name)
	if err := config.Save(dir, c); err != nil {
		return err
	}
	applyToHost(dir, env)
	return nil
}

// oneName returns the one word of args, the name a key command works on.
func oneName(args []string, command string) (string, error) {
	words, _, err := splitFlags(args)
	if err != nil {
		return "", err
	}
	if len(words) != 1 {
		return "", usage(command + " wants a name")
	}
	return words[0], nil
}

// loadKeys returns the config directory and its config. A missing host.json is an empty config.
func loadKeys(configDir string, env Env) (string, *config.Config, error) {
	dir, err := requireDir(configDir, env)
	if err != nil {
		return "", nil, err
	}
	c, err := loadHost(dir, false)
	return dir, c, err
}

// printScoped prints what a scoped key opens, then its key block.
func printScoped(env Env, name string, k config.ScopedKey) error {
	appKey, err := keys.ParseAppKey(k.AppKey)
	if err != nil {
		return err
	}
	block, err := keyBlock(k.Key, appKey)
	if err != nil {
		return err
	}
	fmt.Fprintf(env.Stdout, "Key %q opens: %s\n%s", name, scopeLine(k, env.Now()), block)
	if k.PIN != "" {
		fmt.Fprintln(env.Stdout, pinSet)
	}
	return nil
}

// scopeLine names the services of a scoped key, whether it has a PIN, and when it ends, in local time.
func scopeLine(k config.ScopedKey, now time.Time) string {
	line := "no service"
	if len(k.Services) > 0 {
		line = strings.Join(k.Services, ", ")
	}
	if k.PIN != "" {
		line += " (PIN)"
	}
	switch {
	case k.Expired(now):
		line += " (expired)"
	case !k.Expires.IsZero():
		line += " (until " + k.Expires.Local().Format("2006-01-02 15:04") + ")"
	}
	return line
}

// maxDays bounds --expires in days: a hundred years, well inside what a duration holds.
const maxDays = 36500

// parseAge reads the duration of --expires: days as 7d, or anything time.ParseDuration reads, such as 30m or 2h.
func parseAge(s string) (time.Duration, error) {
	d, err := time.ParseDuration(s)
	if days, ok := strings.CutSuffix(s, "d"); ok {
		var n int
		if n, err = strconv.Atoi(days); err == nil && n <= maxDays {
			d = time.Duration(n) * 24 * time.Hour
		}
	}
	if err != nil || d < time.Second {
		return 0, usage("--expires must be a duration such as 30m, 2h or 7d")
	}
	return d, nil
}
