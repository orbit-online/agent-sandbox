package proc

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// Children returns pid's children, of each of its threads: a child is listed under the thread that forked it
func Children(pid int) ([]string, error) {
	files, err := filepath.Glob(fmt.Sprintf("/proc/%d/task/*/children", pid))
	if err != nil || len(files) == 0 {
		return nil, fmt.Errorf("No threads of %d", pid)
	}
	var children []string
	for _, f := range files {
		data, err := os.ReadFile(f)
		if err != nil && !os.IsNotExist(err) {
			return nil, err
		}
		children = append(children, strings.Fields(string(data))...)
	}
	return children, nil
}
