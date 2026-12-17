package main

import (
	"cosmos-mirror/internal/mirroring"
	"errors"
	"flag"
	"fmt"
	"os"
)

func main() {
	if err := mirroring.SecuredNoAssociationMain(os.Args[1:]); err != nil && !errors.Is(err, flag.ErrHelp) {
		fmt.Fprintln(os.Stderr, "ERROR:", err)
		os.Exit(1)
	}
}
