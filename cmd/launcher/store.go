package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

// Treat the sandbox store as untrusted. Run Nix inside cfg.State with access only to the two store directories.
// Import the closure from the host.
func syncStore(cfg *config, removing func(), progress func(float64)) error {
	dirs := []string{cfg.NixDir, cfg.StoreDir}
	// nixpak follows symlinks at the bind source. The sandbox is stopped during this check.
	if fi, err := os.Lstat(cfg.StoreDir); err == nil && fi.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("%s is a link, which only the sandbox could have put there. Remove it", cfg.StoreDir)
	}
	// A nested mount namespace lets the sandbox replace the store directory even while it is a mount point
	// elsewhere (S12). A symlink check alone misses a replacement directory.
	// Record the device and inode beside /nix, outside the sandbox's writable tree. Key the record by the
	// source path so launchers can share a parent directory.
	idFile := cfg.NixDir + "-store.id"
	if recorded, err := os.ReadFile(idFile); err != nil || strings.TrimSpace(string(recorded)) != devIno(cfg.StoreDir) {
		// An unverified store invalidates both the data and the database. Both directories belong
		// exclusively to the sandbox.
		// Map subordinate IDs too so rm can remove container files. The usual confinement maps only the
		// host user. The sandbox is stopped and rm does not follow symlinks.
		var stale []string
		for _, d := range dirs {
			if _, err := os.Lstat(d); err == nil {
				stale = append(stale, d)
			}
		}
		if len(stale) > 0 {
			fmt.Fprintf(os.Stderr, "%s: %s isn't the store directory this launcher recorded, so %s is deleted and the "+
				"closure copied afresh\n", progName(cfg), cfg.StoreDir, strings.Join(stale, " and "))
			if removing != nil {
				removing()
			}
			rm := exec.Command(cfg.Tools.Unshare, append([]string{"--map-auto", "--map-root-user", "rm", "-rf", "--"},
				stale...)...)
			// unshare runs newuidmap and newgidmap from PATH
			rm.Env = append(os.Environ(), "PATH="+os.Getenv("PATH")+":"+cfg.Tools.WrapperDir)
			if out, err := rm.CombinedOutput(); err != nil {
				return fmt.Errorf("Deleting %s: %w: %s", strings.Join(stale, " and "), err, out)
			}
		}
		// Record the identity before copying so an interrupted copy can resume in the same directory.
		for _, d := range dirs {
			if err := os.MkdirAll(d, 0o755); err != nil {
				return err
			}
		}
		if err := os.WriteFile(idFile+".tmp", []byte(devIno(cfg.StoreDir)+"\n"), 0o644); err != nil {
			return err
		}
		if err := os.Rename(idFile+".tmp", idFile); err != nil {
			return err
		}
	}
	// Dependencies first, as the import needs them
	out, err := exec.Command(cfg.Tools.NixStore, "-qR", cfg.StoreRoots).Output()
	if err != nil {
		return fmt.Errorf("Querying the sandbox closure: %w", err)
	}
	closure := strings.Fields(string(out))
	missingCmd := exec.Command(cfg.State, append(dirs, "--", "store-missing", cfg.StoreRoots)...)
	missingCmd.Stdin = strings.NewReader(strings.Join(closure, "\n") + "\n")
	out, err = missingCmd.Output()
	if err != nil {
		return fmt.Errorf("Comparing the sandbox store: %w", err)
	}
	status, rest, _ := strings.Cut(string(out), "\n")
	if status == "current" {
		return nil
	}
	// The sandbox's reply may select paths from the host closure but must never add paths or change their
	// order.
	invalid := map[string]bool{}
	for _, p := range strings.Fields(rest) {
		invalid[p] = true
	}
	var missing []string
	for _, p := range closure {
		if invalid[p] {
			missing = append(missing, p)
		}
	}
	importCmd := exec.Command(cfg.State, append(dirs, "--", "store-import", cfg.StoreRoots)...)
	importCmd.Stderr = os.Stderr
	if len(missing) == 0 {
		importCmd.Args = append(importCmd.Args, "none")
		if err := importCmd.Run(); err != nil {
			return fmt.Errorf("Rooting the sandbox closure: %w", err)
		}
		return nil
	}
	fmt.Fprintf(os.Stderr, "%s: Copying the sandbox closure to %s\n", progName(cfg), cfg.StoreDir)
	return export(cfg, missing, importCmd, progress)
}

func export(cfg *config, missing []string, importCmd *exec.Cmd, progress func(float64)) error {
	total := narSize(cfg, missing)
	exportCmd := exec.Command(cfg.Tools.NixStore, append([]string{"--export"}, missing...)...)
	exportCmd.Stderr = os.Stderr
	stream, err := exportCmd.StdoutPipe()
	if err != nil {
		return err
	}
	importCmd.Stdin = &counter{r: stream, total: total, progress: progress}
	if err := exportCmd.Start(); err != nil {
		return fmt.Errorf("Exporting the sandbox closure: %w", err)
	}
	importErr := importCmd.Run()
	// An early import failure can also break the exporter's pipe.
	stream.Close()
	exportErr := exportCmd.Wait()
	if importErr != nil {
		return fmt.Errorf("Importing the sandbox closure: %w", importErr)
	}
	if exportErr != nil {
		return fmt.Errorf("Exporting the sandbox closure: %w", exportErr)
	}
	return nil
}

// The export stream is a little longer than the NAR sizes
func narSize(cfg *config, paths []string) int64 {
	out, err := exec.Command(cfg.Tools.NixStore, append([]string{"-q", "--size"}, paths...)...).Output()
	if err != nil {
		return 0
	}
	var sum int64
	for _, f := range strings.Fields(string(out)) {
		n, _ := strconv.ParseInt(f, 10, 64)
		sum += n
	}
	return sum
}

type counter struct {
	r        io.Reader
	n, total int64
	last     float64
	progress func(float64)
}

func (c *counter) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n += int64(n)
	if c.progress != nil && c.total > 0 {
		f := min(float64(c.n)/float64(c.total), 0.99)
		if f-c.last >= 0.01 || errors.Is(err, io.EOF) {
			c.last = f
			c.progress(f)
		}
	}
	return n, err
}

// As stat -c %d:%i prints it
func devIno(path string) string {
	var st unix.Stat_t
	if unix.Stat(path, &st) != nil {
		return ""
	}
	var b bytes.Buffer
	fmt.Fprintf(&b, "%d:%d", st.Dev, st.Ino)
	return b.String()
}
