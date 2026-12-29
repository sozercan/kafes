package main

import (
	"encoding/json"
	"log"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/BurntSushi/toml"
	"github.com/bmatcuk/doublestar/v4"
)

const (
	fork   = "https://github.com/sozercan/IronRDP"
	branch = "kafes/main"
)

func ironrdp(name string) bool {
	return name == "ironrdp" || strings.HasPrefix(name, "ironrdp-")
}

type dependencies struct {
	Normal map[string]any `toml:"dependencies"`
	Build  map[string]any `toml:"build-dependencies"`
	Dev    map[string]any `toml:"dev-dependencies"`
}

func checkSources(path string, table map[string]any) {
	for name, value := range table {
		// A plain version string has no source fields.
		spec, _ := value.(map[string]any)
		if pkg, ok := spec["package"].(string); ok {
			name = pkg
		}
		if !ironrdp(name) {
			continue
		}
		inherited := spec["workspace"] == true && spec["git"] == nil && spec["branch"] == nil
		pinned := spec["rev"] != nil || spec["tag"] != nil || spec["path"] != nil
		if pinned || (!inherited && (spec["git"] != fork || spec["branch"] != branch)) {
			log.Fatalf("%s: %s must use %s on %s", path, name, fork, branch)
		}
	}
}

func checkManifest(path string) []string {
	var manifest struct {
		dependencies
		Target    map[string]dependencies
		Workspace struct {
			Members      []string
			Dependencies map[string]any
		}
	}
	if _, err := toml.DecodeFile(path, &manifest); err != nil {
		log.Fatalf("%s: %v", path, err)
	}
	checkSources(path, manifest.Workspace.Dependencies)
	check := func(d dependencies) {
		checkSources(path, d.Normal)
		checkSources(path, d.Build)
		checkSources(path, d.Dev)
	}
	check(manifest.dependencies)
	for _, target := range manifest.Target {
		check(target)
	}
	return manifest.Workspace.Members
}

type lockfile struct {
	Package []struct{ Name, Source string }
}

// checkIronRDP checks the declared and locked IronRDP sources without resolving the
// Cargo graph, and returns the locked commit.
func checkIronRDP() string {
	for _, member := range checkManifest("Cargo.toml") {
		pattern := filepath.Join(member, "Cargo.toml")
		var opts []doublestar.GlobOption
		if strings.Contains(member, "**") {
			// Don't recurse through symlink cycles.
			opts = append(opts, doublestar.WithNoFollow())
		}
		paths, err := doublestar.FilepathGlob(pattern, opts...)
		if err != nil {
			log.Fatalf("Cargo.toml: invalid member pattern %q: %v", member, err)
		}
		for _, path := range paths {
			checkManifest(path)
		}
	}

	var lock lockfile
	if _, err := toml.DecodeFile("Cargo.lock", &lock); err != nil {
		log.Fatalf("Cargo.lock: %v", err)
	}
	prefix := "git+" + fork + "?branch=" + url.QueryEscape(branch) + "#"
	valid := regexp.MustCompile("^" + regexp.QuoteMeta(prefix) + "[0-9a-f]{40}$")
	var source string
	for _, pkg := range lock.Package {
		if !ironrdp(pkg.Name) {
			continue
		}
		if !valid.MatchString(pkg.Source) {
			log.Fatalf("Cargo.lock: unexpected source for %s: %s", pkg.Name, pkg.Source)
		}
		if source != "" && source != pkg.Source {
			log.Fatalf("Cargo.lock: %s uses a different IronRDP commit", pkg.Name)
		}
		source = pkg.Source
	}
	if source == "" {
		log.Fatal("Cargo.lock: expected one shared IronRDP commit")
	}
	return strings.TrimPrefix(source, prefix)
}

// checkForkHistory checks that the fork's branch still holds the locked commit and the one
// that Kafes locked at `base`, so nobody rewrote it.
func checkForkHistory(locked, base string) {
	text, err := exec.Command("git", "show", base+":Cargo.lock").Output()
	if err != nil {
		log.Fatalf("No Cargo.lock at %s: %v", base, err)
	}
	commits := []string{locked}
	before := regexp.MustCompile(regexp.QuoteMeta(fork) + `[^"]*#([0-9a-f]{40})`).FindSubmatch(text)
	if before != nil && string(before[1]) != locked {
		commits = append(commits, string(before[1]))
	}
	for _, commit := range commits {
		address := "https://api.github.com/repos/" + strings.TrimPrefix(fork, "https://github.com/") +
			"/compare/" + commit + "..." + branch
		request, err := http.NewRequest("GET", address, nil)
		if err != nil {
			log.Fatal(err)
		}
		if token := os.Getenv("GH_TOKEN"); token != "" {
			request.Header.Set("Authorization", "Bearer "+token)
		}
		response, err := http.DefaultClient.Do(request)
		if err != nil {
			log.Fatal(err)
		}
		defer response.Body.Close()
		var result struct{ Status string }
		if response.StatusCode != http.StatusNotFound {
			if err := json.NewDecoder(response.Body).Decode(&result); err != nil || response.StatusCode != http.StatusOK {
				log.Fatalf("%s: %s %v", address, response.Status, err)
			}
		}
		if result.Status != "ahead" && result.Status != "identical" {
			log.Fatalf("Cargo.lock: IronRDP %s is not on the fork's %s. Push it there, and merge into that branch instead of rewriting it.",
				commit, branch)
		}
	}
}
