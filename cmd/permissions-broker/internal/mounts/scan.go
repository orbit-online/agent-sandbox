package mounts

import (
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mountinfo"
	"golang.org/x/sys/unix"
)

// Start tells it from a later process with the same pid. Possible: it holds a file of the filesystem of the grant
// that the daemon can't tie to the files of the grant
type Holder struct {
	Pid      int    `json:"pid"`
	Comm     string `json:"comm"`
	Start    uint64 `json:"start"`
	Possible bool   `json:"possible,omitempty"`
}

var holdersTimeout = 10 * time.Second

// A test hook
var ScanStarts = func() {}

// Each thread may have a working directory, root, file table and mount namespace of its own (unshare on one
// thread), which the entries of the leader don't show
func tasks(pid int) []string {
	entries, _ := os.ReadDir(fmt.Sprintf("/proc/%d/task", pid))
	dirs := make([]string, 0, len(entries))
	for _, e := range entries {
		dirs = append(dirs, fmt.Sprintf("/proc/%d/task/%s", pid, e.Name()))
	}
	return dirs
}

func mntNs(dir string) (uint64, bool) {
	var st unix.Stat_t
	if unix.Stat(dir+"/ns/mnt", &st) != nil {
		return 0, false
	}
	return st.Ino, true
}

type mountView struct {
	m        *GrantMount
	deadline time.Time
	// Every mount of the mountinfo files read, those of the daemon included: a file on none of them is on a detached
	// mount (of a lazy unmount, of open_tree) or in a namespace no process is in
	visible map[uint64]bool
	// copies: the mounts of the grant, and those of their filesystems and roots a process made elsewhere, by id.
	// rebinds: the namespaces holding one, by inode
	copies, rebinds map[uint64]bool
	// The namespaces with a mount of a filesystem of the grant whose line was too long to read its root from
	unsure map[uint64]bool
	// What the mount table of the sandbox has of the filesystems of the grant once the grant is detached, by device
	// and root: another grant, a bind the sandbox started with
	reachRW, reachRO map[string]bool
	tried            map[string]bool
}

// Keeps no line: the sandbox picks how many there are. m1 is read after the detach
func viewMounts(pids []int, m *GrantMount, m1 []mountinfo.Line, deadline time.Time) *mountView {
	v := &mountView{m: m, deadline: deadline, visible: map[uint64]bool{}, copies: map[uint64]bool{},
		rebinds: map[uint64]bool{}, unsure: map[uint64]bool{}, reachRW: map[string]bool{}, reachRO: map[string]bool{},
		tried: map[string]bool{}}
	for _, t := range m.mounts {
		v.copies[t.id] = true
	}
	for _, l := range m1 {
		switch {
		case m.has(l.ID) || !m.onDev(l.Dev) || l.Cut:
		case l.RO:
			v.reachRO[l.Dev+" "+l.Root] = true
		default:
			v.reachRW[l.Dev+" "+l.Root] = true
		}
	}
	eachMount("/proc/self/mountinfo", deadline, func(l mountinfo.Line) { v.visible[l.ID] = true })
	seen := map[uint64]bool{}
	for _, pid := range pids {
		for _, task := range tasks(pid) {
			if time.Now().After(deadline) {
				return v
			}
			ns, ok := mntNs(task)
			if !ok || seen[ns] {
				continue
			}
			seen[ns] = true
			eachMount(task+"/mountinfo", deadline, func(l mountinfo.Line) {
				v.visible[l.ID] = true
				switch {
				case m.has(l.ID):
					v.rebinds[ns] = true
				case !m.onDev(l.Dev):
					// Not a filesystem of the grant, so not propagated from its mounts, whatever its peer group
				case l.Cut:
					v.unsure[ns] = true
				case v.reachRW[l.Dev+" "+l.Root] || l.RO && v.reachRO[l.Dev+" "+l.Root]:
					// No more than the sandbox's own mount table gives it: not the ended grant's
				case m.copyOf(l):
					v.copies[l.ID] = true
					v.rebinds[ns] = true
				}
			})
		}
	}
	return v
}

type until struct {
	r        io.Reader
	deadline time.Time
}

func (u until) Read(p []byte) (int, error) {
	if time.Now().After(u.deadline) {
		return 0, io.EOF
	}
	return u.r.Read(p)
}

// A namespace holds as many mounts, with lines as long, as the sandbox likes
func eachMount(path string, deadline time.Time, mount func(mountinfo.Line)) {
	f, err := os.Open(path)
	if err != nil {
		return
	}
	defer f.Close()
	_ = mountinfo.Each(until{f, deadline}, func(l mountinfo.Line) bool {
		mount(l)
		return true
	})
}

func HoldersAfter(s Sandbox, m *GrantMount) []Holder {
	ScanStarts()
	deadline := time.Now().Add(holdersTimeout)
	pids := s.Members()
	// Without the sandbox's mount table, everything of the grant's filesystem and root counts
	m1, _ := s.Mountinfo()
	v := viewMounts(pids, m, m1, deadline)
	var hs []Holder
	for _, pid := range pids {
		if time.Now().After(deadline) {
			break
		}
		held, possible := v.holds(pid)
		if !held {
			var maybe bool
			held, maybe = v.mapped(pid)
			possible = possible || maybe
		}
		if held || possible {
			comm, _ := os.ReadFile(fmt.Sprintf("/proc/%d/comm", pid))
			if start, ok := StartTime(pid); ok {
				hs = append(hs, Holder{Pid: pid, Comm: strings.TrimSpace(string(comm)), Start: start, Possible: !held})
			}
		}
	}
	if time.Now().After(deadline) {
		slog.Warn("Holders' scan cut short", "after", holdersTimeout)
	}
	return hs
}

func (v *mountView) holds(pid int) (held, possible bool) {
	for _, task := range tasks(pid) {
		ns, ok := mntNs(task)
		if ok && v.rebinds[ns] {
			return true, false
		}
		possible = possible || ok && v.unsure[ns]
		paths := []string{task + "/cwd", task + "/root"}
		entries, _ := os.ReadDir(task + "/fd")
		for _, e := range entries {
			paths = append(paths, task+"/fd/"+e.Name())
		}
		for _, p := range paths {
			// Per file: a process has as many threads, each with as many open files, as the sandbox likes
			if time.Now().After(v.deadline) {
				return false, possible
			}
			h, maybe := v.file(p)
			if h {
				return true, false
			}
			possible = possible || maybe
		}
	}
	return false, possible
}

// A file on a mount no mountinfo shows is on a detached mount: of the grant if /proc names one of its files, possibly
// of the grant if not
func (v *mountView) file(path string) (held, possible bool) {
	var stx unix.Statx_t
	if unix.Statx(unix.AT_FDCWD, path, 0, unix.STATX_MNT_ID|unix.STATX_INO, &stx) != nil ||
		stx.Mask&unix.STATX_MNT_ID == 0 {
		return false, false
	}
	if v.copies[stx.Mnt_id] {
		return true, false
	}
	dev := unix.Mkdev(stx.Dev_major, stx.Dev_minor)
	if v.visible[stx.Mnt_id] || !slices.ContainsFunc(v.m.mounts, func(t treeMount) bool { return t.srcDev == dev }) {
		return false, false
	}
	link, err := os.Readlink(path)
	if err == nil && v.contains(link, stx.Ino) {
		return true, false
	}
	return false, true
}

// /proc names a file on a detached mount relative to its root, and one on a copy below its mount point, so every tail
// of path is looked up beneath each mount of the grant
func (v *mountView) contains(path string, ino uint64) bool {
	if strings.HasSuffix(path, " (deleted)") {
		return false
	}
	key := fmt.Sprintf("%d %s", ino, path)
	if known, ok := v.tried[key]; ok {
		return known
	}
	parts := strings.Split(strings.Trim(path, "/"), "/")
	found := false
	for i := 0; i <= len(parts) && !found && time.Now().Before(v.deadline); i++ {
		for _, t := range v.m.mounts {
			st, ok := inMount(t, strings.Join(parts[i:], "/"))
			if found = ok && st.Ino == ino && st.Dev == t.srcDev; found {
				break
			}
		}
	}
	v.tried[key] = found
	return found
}

func inMount(t treeMount, rel string) (unix.Stat_t, bool) {
	var st unix.Stat_t
	if t.fd == nil {
		return st, false
	}
	if rel == "" {
		rel = "."
	}
	fd, err := unix.Openat2(int(t.fd.Fd()), rel, &unix.OpenHow{Flags: unix.O_PATH | unix.O_NOFOLLOW | unix.O_CLOEXEC,
		Resolve: unix.RESOLVE_BENEATH | unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_NO_MAGICLINKS | unix.RESOLVE_NO_XDEV})
	if err != nil {
		return st, false
	}
	defer unix.Close(fd)
	return st, unix.Fstat(fd, &st) == nil
}

// Not map_files, which would give the mount of each mapping: following its links takes CAP_SYS_ADMIN or
// CAP_CHECKPOINT_RESTORE in the initial user namespace. maps gives the device of the superblock
func (v *mountView) mapped(pid int) (held, possible bool) {
	f, err := os.Open(fmt.Sprintf("/proc/%d/maps", pid))
	if err != nil {
		return false, false
	}
	defer f.Close()
	_ = mountinfo.EachLine(f, func(text []byte, cut bool) bool {
		if !time.Now().Before(v.deadline) {
			return false
		}
		dev, ino, path, ok := parseMapsLine(string(text))
		if !ok || ino == 0 || !slices.ContainsFunc(v.m.mounts, func(t treeMount) bool { return t.sbDev == dev }) {
			return true
		}
		if cut {
			// A file of the grant's filesystem whose path is too long to read, so not looked up beneath the grant
			possible = true
			return true
		}
		if p, deleted := strings.CutSuffix(path, " (deleted)"); deleted {
			dir := strings.TrimPrefix(filepath.Dir(p), "/")
			possible = possible || slices.ContainsFunc(v.m.mounts, func(t treeMount) bool {
				st, ok := inMount(t, dir)
				return ok && st.Mode&unix.S_IFMT == unix.S_IFDIR
			})
			return true
		}
		held = v.contains(path, ino)
		return !held
	})
	return held, possible && !held
}

// The path may hold spaces
func parseMapsLine(line string) (dev, ino uint64, path string, ok bool) {
	var f [5]string
	rest := line
	for i := range f {
		rest = strings.TrimLeft(rest, " ")
		f[i], rest, _ = strings.Cut(rest, " ")
	}
	major, minor, found := strings.Cut(f[3], ":")
	maj, err1 := strconv.ParseUint(major, 16, 32)
	mn, err2 := strconv.ParseUint(minor, 16, 32)
	ino, err3 := strconv.ParseUint(f[4], 10, 64)
	if !found || err1 != nil || err2 != nil || err3 != nil {
		return 0, 0, "", false
	}
	return unix.Mkdev(uint32(maj), uint32(mn)), ino, strings.TrimLeft(rest, " "), true
}

// StartTime is field 22 of /proc/<pid>/stat. None for a zombie, which holds nothing any more
func StartTime(pid int) (uint64, bool) {
	data, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return 0, false
	}
	// The command name, in parentheses, may hold anything: the fields follow its last ')'
	i := strings.LastIndexByte(string(data), ')')
	if i < 0 {
		return 0, false
	}
	f := strings.Fields(string(data[i+1:]))
	if len(f) < 20 || f[0] == "Z" || f[0] == "X" {
		return 0, false
	}
	start, err := strconv.ParseUint(f[19], 10, 64)
	return start, err == nil
}
