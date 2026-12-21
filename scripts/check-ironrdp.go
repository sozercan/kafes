// Check the declared and locked IronRDP sources without resolving the Cargo graph.
package main

import (
	"log"
	"net/url"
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

func main() {
	log.SetFlags(0)
	for _, member := range checkManifest("../Cargo.toml") {
		pattern := filepath.Join("..", member, "Cargo.toml")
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

	var lock struct {
		Package []struct{ Name, Source string }
	}
	if _, err := toml.DecodeFile("../Cargo.lock", &lock); err != nil {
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
}
