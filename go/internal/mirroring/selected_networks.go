package mirroring

func SelectedMain(args []string) error {
	return workspaceIdentityMain(args, "selected-networks", &selectedNetwork{})
}

func SelectedTransitionMain(args []string) error {
	return workspaceIdentityMain(args, "selected-nsp-transition", &nspNetwork{mode: "Learning", selected: true})
}

func SelectedEnforcedMain(args []string) error {
	return workspaceIdentityMain(args, "selected-nsp-enforced", &nspNetwork{mode: "Enforced", selected: true})
}
