package main

import (
	"encoding/json"
	"io"
	"os"
	"reflect"
	"strings"
	"testing"
)

// Exercise the published CLI contract without starting a daemon or requiring
// configuration, network access, or a built container.
func TestPublicVersionCLI(t *testing.T) {
	for _, arg := range []string{"version", "--version"} {
		t.Run(arg, func(t *testing.T) {
			oldArgs, oldStdout := os.Args, os.Stdout
			out, err := os.CreateTemp(t.TempDir(), "version-*.json")
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() {
				os.Args, os.Stdout = oldArgs, oldStdout
				out.Close()
			})
			os.Args = []string{"wow-sidecar", arg}
			os.Stdout = out
			if err := run(); err != nil {
				t.Fatal(err)
			}
			if _, err := out.Seek(0, io.SeekStart); err != nil {
				t.Fatal(err)
			}
			raw, err := io.ReadAll(out)
			if err != nil {
				t.Fatal(err)
			}
			if !strings.HasSuffix(string(raw), "\n") || strings.Count(string(raw), "\n") != 1 {
				t.Fatalf("version must be one newline-terminated JSON record: %q", raw)
			}
			var got map[string]string
			if err := json.Unmarshal(raw, &got); err != nil {
				t.Fatal(err)
			}
			want := map[string]string{
				"product":         "wow-sidecar",
				"source_revision": sourceRevision,
				"build_version":   buildVersion,
			}
			if !reflect.DeepEqual(got, want) {
				t.Fatalf("version = %#v; want %#v", got, want)
			}
		})
	}
}
