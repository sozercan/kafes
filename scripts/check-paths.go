package main

import (
	"log"
	"os"
	"regexp"
	"slices"
	"strings"
)

// The iOS app takes some files from the Mac app. A change to one must start the iOS workflow,
// which lists them, since most of the Mac app does not matter to it.
func checkPaths() {
	const project, workflow = "ios/Kafes.xcodeproj/project.pbxproj", ".github/workflows/ios.yml"
	read := func(file string) string {
		text, err := os.ReadFile(file)
		if err != nil {
			log.Fatal(err)
		}
		return string(text)
	}
	var listed []string
	for _, match := range regexp.MustCompile(`(?m)^      - '([^']+)'$`).FindAllStringSubmatch(read(workflow), -1) {
		listed = append(listed, match[1])
	}
	shared := regexp.MustCompile(`path = "?\.\./([^;"]+)"?;`).FindAllStringSubmatch(read(project), -1)
	if len(shared) == 0 {
		log.Fatalf("%s: shares no files where check-paths.go looks", project)
	}
	for _, match := range shared {
		file := match[1]
		if !slices.ContainsFunc(listed, func(path string) bool {
			folder, all := strings.CutSuffix(path, "**")
			return path == file || all && strings.HasPrefix(file, folder)
		}) {
			log.Fatalf("%s: does not start for %s, which the iOS app uses", workflow, file)
		}
	}
}
