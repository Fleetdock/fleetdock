//go:build unix

package executor

import (
	"os"
	"syscall"
	"testing"
)

// The agent runs with UMask=0077: the mounted directory must still be
// enterable by the engine's user.
func TestWriteTLSFilesUnderRestrictiveUmask(t *testing.T) {
	t.Setenv("FLEETDOCK_STATE_DIR", t.TempDir())
	old := syscall.Umask(0o077)
	defer syscall.Umask(old)
	dir, err := writeTLSFiles("dbm-umask", &TLSFiles{CertPEM: "CERT", KeyPEM: "KEY", CAPEM: "CA"})
	if err != nil {
		t.Fatalf("writeTLSFiles: %v", err)
	}
	st, err := os.Stat(dir)
	if err != nil {
		t.Fatal(err)
	}
	if st.Mode().Perm() != 0o755 {
		t.Errorf("directory mode = %v, want 0755", st.Mode().Perm())
	}
}
