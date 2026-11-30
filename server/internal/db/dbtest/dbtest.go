// Package dbtest opens a migrated scratch database for tests.
package dbtest

import (
	"database/sql"
	"path/filepath"
	"testing"

	"github.com/jonwilkey/ptt/server/internal/db"
)

// New opens a fresh database in t's temp directory, applies every migration and closes it when
// the test ends.
func New(t *testing.T) *sql.DB {
	t.Helper()
	d, err := db.Open(t.Context(), filepath.Join(t.TempDir(), "pttd.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = d.Close() })
	m, err := db.NewMigrator(d, nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := m.Up(t.Context()); err != nil {
		t.Fatal(err)
	}
	return d
}
