// Copyright 2026 The Gitea Authors. All rights reserved.
// SPDX-License-Identifier: MIT

package app

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"sync/atomic"
	"testing"
	"time"

	"gitea.dev/cli/internal/extensions/github"
	"gitea.dev/cli/internal/version"

	"github.com/stretchr/testify/require"
)

func TestDetectInstallation(t *testing.T) {
	for _, tc := range []struct {
		path, stamped, goos string
		want                installKind
	}{
		{"/home/alice/.local/bin/bh", "1.0.0", "linux", installScript},
		{"/usr/local/bin/bh", "1.0.0-rc1", "darwin", installScript},
		{"/opt/homebrew/Cellar/branchspire-cli/1.0.0/bin/bh", "1.0.0", "darwin", installHomebrew},
		{"/usr/bin/bh", "1.0.0", "linux", installPackage},
		{"/usr/bin/bh", "1.0.0", "darwin", installScript},
		{"/nix/store/abc-branchspire-cli-1.0.0/bin/bh", "1.0.0", "linux", installNix},
		{"/home/alice/src/cli/bh", "1.0.0+3-gabcdef0", "linux", installSource},
		{"/home/alice/src/cli/bh", "development", "linux", installSource},
	} {
		require.Equal(t, tc.want, detectInstallation(tc.path, tc.stamped, tc.goos).kind, tc.path)
	}
}

// releaseServer serves bh's latest GitHub release v0.3.0, counting the requests for it, and its
// build for this system, whose recorded digest is digest, or the build's own digest when digest
// is empty. It also serves the build from GITEA_CLI_DOWNLOAD_URL, with its .sha256 sidecar. other
// serves the remaining requests.
func releaseServer(t *testing.T, build []byte, digest string, requests *atomic.Int32, other http.HandlerFunc) *httptest.Server {
	t.Helper()
	platform, err := releasePlatform(runtime.GOOS, runtime.GOARCH)
	require.NoError(t, err)
	assetName := "branchspire-cli-0.3.0-" + platform
	overridePath := "/branchspire-cli/0.3.0/" + assetName
	if digest == "" {
		sum := sha256.Sum256(build)
		digest = hex.EncodeToString(sum[:])
	}
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/repos/" + releaseOwner + "/" + releaseName + "/releases/latest":
			requests.Add(1)
			downloadURL := "http://" + r.Host + "/download/v0.3.0/" + assetName
			_, _ = fmt.Fprintf(w, `{"tag_name":"v0.3.0","html_url":"https://github.com/aayushpokhrel49/branchspire-cli/releases/tag/v0.3.0","published_at":%q,"assets":[{"name":%q,"browser_download_url":%q,"digest":"sha256:%s"}]}`, time.Now().Add(-48*time.Hour).Format(time.RFC3339), assetName, downloadURL, digest)
		case "/download/v0.3.0/" + assetName:
			_, _ = w.Write(build)
		case overridePath:
			_, _ = w.Write(build)
		case overridePath + ".sha256":
			_, _ = fmt.Fprintf(w, "%s  %s\n", digest, assetName)
		default:
			if other == nil {
				t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
				return
			}
			other(w, r)
		}
	}))
}

// releaseDeps runs bh 0.2.0, installed by the install script at the returned path, against server.
func releaseDeps(t *testing.T, server *httptest.Server, env map[string]string) (Dependencies, string) {
	t.Helper()
	stamped := version.Version
	version.Version = "0.2.0"
	t.Cleanup(func() { version.Version = stamped })
	executable := filepath.Join(t.TempDir(), "bh")
	require.NoError(t, os.WriteFile(executable, []byte("bh 0.2.0"), 0o755))
	deps, _, _ := testDeps(t)
	deps.Executable = func() (string, error) { return executable, nil }
	deps.Getenv = envFunc(env)
	deps.GitHub = func() github.Client {
		return github.Client{API: server.URL, HTTP: server.Client()}
	}
	return deps, executable
}

func TestUpgrade(t *testing.T) {
	t.Run("replaces the executable", func(t *testing.T) {
		var requests atomic.Int32
		server := releaseServer(t, []byte("bh 0.3.0"), "", &requests, nil)
		defer server.Close()
		deps, executable := releaseDeps(t, server, nil)
		require.NoError(t, Execute(context.Background(), deps, []string{"upgrade", "--yes"}))
		require.Equal(t, int32(1), requests.Load())
		data, err := os.ReadFile(executable)
		require.NoError(t, err)
		require.Equal(t, "bh 0.3.0", string(data))
		entries, err := os.ReadDir(filepath.Dir(executable))
		require.NoError(t, err)
		require.Len(t, entries, 1)
	})
	t.Run("uses GITEA_CLI_DOWNLOAD_URL when set", func(t *testing.T) {
		var requests atomic.Int32
		server := releaseServer(t, []byte("bh 0.3.0"), "", &requests, nil)
		defer server.Close()
		deps, executable := releaseDeps(t, server, map[string]string{"GITEA_CLI_DOWNLOAD_URL": server.URL + "/branchspire-cli"})
		require.NoError(t, Execute(context.Background(), deps, []string{"upgrade", "--yes"}))
		data, err := os.ReadFile(executable)
		require.NoError(t, err)
		require.Equal(t, "bh 0.3.0", string(data))
	})
	t.Run("takes a nightly build from the directory that the CDN does not cache for long", func(t *testing.T) {
		platform, err := releasePlatform(runtime.GOOS, runtime.GOARCH)
		require.NoError(t, err)
		file := "branchspire-cli-main-nightly-" + platform
		build := []byte("bh nightly")
		digest := sha256.Sum256(build)
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/branchspire-cli/main-nightly/" + file:
				_, _ = w.Write(build)
			case "/branchspire-cli/main-nightly/" + file + ".sha256":
				_, _ = fmt.Fprintf(w, "%x  %s\n", digest, file)
			default:
				w.WriteHeader(http.StatusNotFound)
			}
		}))
		defer server.Close()
		deps, executable := releaseDeps(t, server, map[string]string{"GITEA_CLI_DOWNLOAD_URL": server.URL + "/branchspire-cli"})
		require.NoError(t, Execute(context.Background(), deps, []string{"upgrade", "--nightly", "--yes"}))
		data, err := os.ReadFile(executable)
		require.NoError(t, err)
		require.Equal(t, build, data)
	})
	t.Run("removes the old executable on Windows when it no longer runs", func(t *testing.T) {
		dir := t.TempDir()
		executable, staged := filepath.Join(dir, "bh.exe"), filepath.Join(dir, "bh.new")
		require.NoError(t, os.WriteFile(executable, []byte("old"), 0o755))
		require.NoError(t, os.WriteFile(staged, []byte("new"), 0o755))
		require.NoError(t, replaceExecutable(staged, executable, "windows"))
		entries, err := os.ReadDir(dir)
		require.NoError(t, err)
		require.Len(t, entries, 1)
	})
	t.Run("keeps the executable on a checksum mismatch", func(t *testing.T) {
		var requests atomic.Int32
		server := releaseServer(t, []byte("bh 0.3.0"), hex.EncodeToString(make([]byte, 32)), &requests, nil)
		defer server.Close()
		deps, executable := releaseDeps(t, server, nil)
		err := Execute(context.Background(), deps, []string{"upgrade", "--yes"})
		require.ErrorContains(t, err, "but its checksum file lists 0000")
		data, err := os.ReadFile(executable)
		require.NoError(t, err)
		require.Equal(t, "bh 0.2.0", string(data))
		entries, err := os.ReadDir(filepath.Dir(executable))
		require.NoError(t, err)
		require.Len(t, entries, 1)
	})
	t.Run("leaves Homebrew installations to brew", func(t *testing.T) {
		var requests atomic.Int32
		server := releaseServer(t, nil, "", &requests, nil)
		defer server.Close()
		deps, _ := releaseDeps(t, server, nil)
		deps.Executable = func() (string, error) { return "/opt/homebrew/Cellar/branchspire-cli/0.2.0/bin/bh", nil }
		err := Execute(context.Background(), deps, []string{"upgrade", "--yes"})
		require.EqualError(t, err, "bh was installed with Homebrew; upgrade it with brew upgrade branchspire-cli")
		require.Zero(t, requests.Load())
	})
}

func TestReleaseChecksumFallsBackToChecksumsFile(t *testing.T) {
	file := "branchspire-cli-0.3.0-linux-amd64"
	digest := hex.EncodeToString(make([]byte, 32))
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/checksums.txt" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		_, _ = fmt.Fprintf(w, "%s  %s\n", digest, file)
	}))
	defer server.Close()
	client := github.Client{API: server.URL, HTTP: server.Client()}
	asset := github.Asset{Name: file, URL: server.URL + "/asset"}
	release := github.Release{Tag: "v0.3.0", Assets: []github.Asset{asset, {Name: "checksums.txt", URL: server.URL + "/checksums.txt"}}}
	got, err := releaseChecksum(context.Background(), client, release, asset, file)
	require.NoError(t, err)
	require.Equal(t, digest, got)
}

func TestUpdateNotifier(t *testing.T) {
	var requests atomic.Int32
	server := releaseServer(t, nil, "", &requests, nil)
	defer server.Close()
	deps, _ := releaseDeps(t, server, nil)
	deps.Streams.OutTTY, deps.Streams.ErrTTY = true, true
	diagnostics := &bytes.Buffer{}
	deps.Streams.ErrOut = diagnostics

	_, a := newRoot(deps)
	state, err := a.latestRelease(context.Background())
	require.NoError(t, err)
	require.Equal(t, "0.3.0", state.Latest)
	require.Equal(t, int32(1), requests.Load())
	require.NoError(t, a.saveUpdateState(state))

	require.NoError(t, Execute(context.Background(), deps, []string{"version"}))
	require.Equal(t, "\nA new release of bh is available: 0.2.0 → 0.3.0\nTo upgrade, run: bh upgrade\nhttps://github.com/aayushpokhrel49/branchspire-cli/releases/tag/v0.3.0\n", withoutANSI(diagnostics.String()))

	diagnostics.Reset()
	require.NoError(t, Execute(context.Background(), deps, []string{"version"}))
	require.Empty(t, diagnostics.String(), "told within a day")
	require.Equal(t, int32(1), requests.Load(), "checked within a day")
}
