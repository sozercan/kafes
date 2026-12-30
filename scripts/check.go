// Check what no compiler sees: the IronRDP fork, facts that several files repeat, the
// files that start the iOS workflow, and links in the documentation. Run with `go -C scripts run .`, and with `-base origin/main`
// to also check on GitHub that the fork's branch was not rewritten since that revision.
package main

import (
	"flag"
	"log"
	"os"
)

func main() {
	log.SetFlags(0)
	base := flag.String("base", "", "check the fork's history on GitHub since this revision of Kafes")
	flag.Parse()
	if err := os.Chdir(".."); err != nil {
		log.Fatal(err)
	}
	locked := checkIronRDP()
	checkFacts()
	checkPaths()
	checkLinks()
	if *base != "" {
		checkForkHistory(locked, *base)
	}
}
