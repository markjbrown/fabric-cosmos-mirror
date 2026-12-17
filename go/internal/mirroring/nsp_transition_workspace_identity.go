package mirroring

func NspTransitionMain(args []string) error {
	return workspaceIdentityMain(args, "nsp-transition-workspace-identity", &nspNetwork{mode: "Learning"})
}
