package main

import (
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
)

var (
	fence   = regexp.MustCompile("(?ms)^ *```.*?^ *```$")
	heading = regexp.MustCompile(`(?m)^#+ +(.+?)\s*$`)
	link    = regexp.MustCompile(`\]\(([^)\s]+)\)|(?:href|src)="([^"]+)"`)
	script  = regexp.MustCompile(`\bscripts/[\w.-]+\w`)
	symbols = regexp.MustCompile(`[^\p{L}\p{N} _-]`)
)

// anchors lists the fragments GitHub gives the headings of a Markdown file.
func anchors(text string) map[string]bool {
	found := map[string]bool{}
	for _, match := range heading.FindAllStringSubmatch(fence.ReplaceAllString(text, ""), -1) {
		slug := strings.ReplaceAll(symbols.ReplaceAllString(strings.ToLower(match[1]), ""), " ", "-")
		unique := slug
		for i := 1; found[unique]; i++ {
			unique = fmt.Sprintf("%s-%d", slug, i)
		}
		found[unique] = true
	}
	return found
}

// checkLinks checks that relative links, their anchors and mentioned scripts exist.
func checkLinks() {
	list, err := exec.Command("git", "ls-files", "-z", "*.md").Output()
	if err != nil {
		log.Fatalf("git ls-files: %v", err)
	}
	for _, path := range strings.Split(strings.Trim(string(list), "\x00"), "\x00") {
		text, err := os.ReadFile(path)
		if os.IsNotExist(err) {
			continue // Deleted, not yet committed.
		} else if err != nil {
			log.Fatal(err)
		}
		for _, name := range script.FindAllString(string(text), -1) {
			if _, err := os.Stat(name); err != nil {
				log.Fatalf("%s: %s does not exist", path, name)
			}
		}
		for _, match := range link.FindAllStringSubmatch(string(text), -1) {
			target := match[1] + match[2]
			if strings.Contains(target, ":") {
				continue
			}
			file, fragment, _ := strings.Cut(target, "#")
			linked := path
			if strings.HasPrefix(file, "/") {
				linked = file[1:]
			} else if file != "" {
				linked = filepath.Join(filepath.Dir(path), file)
			}
			if _, err := os.Stat(linked); err != nil {
				log.Fatalf("%s: broken link %s", path, target)
			}
			if fragment != "" && filepath.Ext(linked) == ".md" {
				destination, err := os.ReadFile(linked)
				if err != nil {
					log.Fatal(err)
				}
				if !anchors(string(destination))[fragment] {
					log.Fatalf("%s: no heading for %s", path, target)
				}
			}
		}
	}
}
