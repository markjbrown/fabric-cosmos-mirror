package main

import (
	"errors"
	"flag"
	"fmt"
	"os"

	"cosmos-mirror/internal/mirroring"
)

func main() {
	if err := mirroring.PrivateFirewallMain(os.Args[1:]); err != nil && !errors.Is(err, flag.ErrHelp) {
		fmt.Fprintln(os.Stderr, "ERROR:", err)
		os.Exit(1)
	}
}
