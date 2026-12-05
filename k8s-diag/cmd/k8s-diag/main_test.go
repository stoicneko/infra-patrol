package main

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

const testKubeconfig = `apiVersion: v1
kind: Config
clusters:
- name: c
  cluster:
    server: https://127.0.0.1:6443
contexts:
- name: c
  context:
    cluster: c
    user: u
current-context: c
users:
- name: u
  user:
    token: test
`

// KUBECONFIG may hold a list of files (":" on Unix, ";" on Windows); kubectl merges them.
func TestBuildClientsetAcceptsKubeconfigList(t *testing.T) {
	dir := t.TempDir()
	cfg := filepath.Join(dir, "config")
	if err := os.WriteFile(cfg, []byte(testKubeconfig), 0o600); err != nil {
		t.Fatal(err)
	}
	missing := filepath.Join(dir, "missing")
	t.Setenv("KUBECONFIG", missing+string(os.PathListSeparator)+cfg)

	if _, err := buildClientset(""); err != nil {
		t.Fatalf("expected KUBECONFIG list to load, got %v", err)
	}
}

func TestBuildClientsetSetsRequestTimeout(t *testing.T) {
	dir := t.TempDir()
	cfg := filepath.Join(dir, "config")
	if err := os.WriteFile(cfg, []byte(testKubeconfig), 0o600); err != nil {
		t.Fatal(err)
	}
	restCfg, err := loadRestConfig(cfg)
	if err != nil {
		t.Fatal(err)
	}
	if restCfg.Timeout <= 0 || restCfg.Timeout > time.Minute {
		t.Fatalf("expected a bounded API timeout, got %v", restCfg.Timeout)
	}
}
