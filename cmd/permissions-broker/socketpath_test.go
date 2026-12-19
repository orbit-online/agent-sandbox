package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The longest sandbox name, <app>[-<launcher>], that the module takes. The eval tests read it from here, so the cap of
// the module and this test can't drift apart
const sandboxNameMax = 47

// A socket path holds at most 107 bytes and a NUL; /run/user/4294967294 is the longest runtime dir
func TestSocketPathsAtSandboxNameCap(t *testing.T) {
	t.Chdir(t.TempDir())
	runtime := strings.Repeat("r", len("/run/user/4294967294"))
	for _, n := range []int{sandboxNameMax, sandboxNameMax + 1} {
		dir := filepath.Join(runtime, "agent-sandbox", strings.Repeat("a", n)+"-permissions")
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		for _, path := range []string{dir + "-control.sock", filepath.Join(dir, "request.sock")} {
			if n == sandboxNameMax && len(path) != 107 {
				t.Errorf("%s is %d bytes for a name of %d, want 107", path, len(path), n)
			}
			ln, err := listen(path)
			if (err == nil) != (n <= sandboxNameMax) {
				t.Errorf("Listen on %d bytes, for a sandbox name of %d: %v", len(path), n, err)
			}
			if err == nil {
				ln.Close()
			}
		}
	}
}
