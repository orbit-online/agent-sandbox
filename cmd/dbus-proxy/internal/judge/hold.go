package judge

// Called with mu held.
func (j *Judge) holdFor(n int) {
	j.syncing += n
	if j.synced == nil {
		j.synced = make(chan struct{})
	}
}

// Called with mu held.
func (j *Judge) syncDone() {
	if j.syncing == 0 && j.synced != nil {
		close(j.synced)
		j.synced = nil
	}
}

// Held is closed once the next message of the client may be judged, or nil when it may be now. After Hello the proxy
// first learns who owns the names the rules mention, so that a call right away by the unique name of an owner passes.
func (j *Judge) Held() <-chan struct{} {
	j.mu.Lock()
	defer j.mu.Unlock()
	return j.synced
}

// Called with mu held.
func (j *Judge) lookupNames(names []string, fakes *[][]byte) error {
	for _, name := range names {
		if err := j.fakeCall(fakes, busCall("AddMatch", ownerMatch(name)), expect{kind: expectFakeMatch}); err != nil {
			return err
		}
		if err := j.fakeCall(fakes, busCall("GetNameOwner", name), expect{kind: expectFakeOwner, name: name, sync: true}); err != nil {
			return err
		}
		j.holdFor(1)
	}
	return nil
}
